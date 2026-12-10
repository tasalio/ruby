# frozen_string_literal: true

require "logger"
require "net/http"
require "uri"
require_relative "tasalio/version"
require_relative "tasalio/redact"
require_relative "tasalio/normalize"
require_relative "tasalio/scope"
require_relative "tasalio/errors"
require_relative "tasalio/tracing"
require_relative "tasalio/logger"
require_relative "tasalio/heartbeat"
require_relative "tasalio/transport"
require_relative "tasalio/client"
require_relative "tasalio/middleware"

module Tasalio
  INIT = Mutex.new
  DEFAULT_INTEGRATIONS = %w[net_http uncaught rake warden sidekiq sidekiq_cron resque otel rails active_job action_cable
                            solid_queue rails_logger notifications].freeze

  class << self
    attr_reader :client
    attr_writer :root

    # Framework defaults (environment, service, logger) under the app's own options. Set by the Railtie.
    def defaults
      @defaults ||= {}
    end

    def root
      @root ||= Dir.pwd
    end

    def init(options = nil)
      INIT.synchronize do
        if @client
          @client.say(:warn, "Tasalio.init was called twice; the first client is kept", :init_twice)
          return @client
        end
        @client = Client.new(options, defaults)
        install(@client)
        @client
      end
    rescue StandardError => e
      default_logger.error("[tasalio] init failed: #{e.class}: #{Tasalio::Errors.message(e)}")
      @client
    end

    def integration?(name)
      opts = @client&.options or return false
      opts[:default_integrations] && !opts[:disabled_integrations].map(&:to_s).include?(name)
    end

    # Marks jobs enqueued in the block as runs of the heartbeat named after the scheduled job (a Solid Queue task key,
    # a sidekiq-cron name). schedule is the scheduler's own: a cron line, or an interval in seconds (3600, 1.hour). It
    # rides on the job as the monitor's settings.
    def scheduled(name, schedule = nil)
      mark = heartbeat_mark(name.to_s, schedule)
      return yield unless mark

      previous = Fiber[:tasalio_heartbeat]
      Fiber[:tasalio_heartbeat] = mark
      begin
        yield
      ensure
        Fiber[:tasalio_heartbeat] = previous
      end
    end

    def default_logger
      @default_logger ||= ::Logger.new($stderr, level: ::Logger::INFO)
    end

    def capture_exception(...) = call(:capture_exception, "", ...)
    def capture_message(...) = call(:capture_message, "", ...)
    def track(...) = call(:track, nil, ...)
    def identify(...) = call(:identify, nil, ...)
    def set_traits(...) = call(:set_traits, nil, ...)
    def unset_traits(...) = call(:unset_traits, nil, ...)
    def set_user(...) = call(:set_user, nil, ...)
    def reset(...) = call(:reset, nil, ...)
    def set_tag(...) = call(:set_tag, nil, ...)
    def set_tags(...) = call(:set_tags, nil, ...)
    def set_context(...) = call(:set_context, nil, ...)
    def register(...) = call(:register, nil, ...)
    def unregister(...) = call(:unregister, nil, ...)
    def add_breadcrumb(...) = call(:add_breadcrumb, nil, ...)
    def check_in(...) = call(:check_in, false, ...)
    def flush(...) = call(:flush, true, ...)
    def close(...) = call(:close, true, ...)
    def scope_from_request(...) = call(:scope_from_request, nil, ...)
    def enter_scope(...) = call(:enter_scope, nil, ...)

    def with_scope(*args, &block)
      @client ? @client.with_scope(*args, &block) : block&.call
    end

    def start_span(*args, &block)
      @client ? @client.start_span(*args, &block) : block&.call(nil)
    end

    def with_heartbeat(*args, &block)
      @client ? @client.with_heartbeat(*args, &block) : block&.call
    end
    alias monitor with_heartbeat

    def start_heartbeat(...)
      @client ? @client.start_heartbeat(...) : Heartbeat.new(nil, nil, 0, 0)
    end

    def logger
      @client&.logger || (@inert_logger ||= ::Logger.new(nil))
    end

    private

    # [name, monitor] for a scheduled job with a heartbeat, nil for one without. A job that runs more often than once
    # a minute has none: a minute is the server's floor.
    def heartbeat_mark(name, schedule)
      client = @client
      return nil unless client&.scheduled_heartbeat(name)

      every = schedule.to_i if schedule.is_a?(Numeric) # is_a?, not ===, so an ActiveSupport::Duration counts
      parsed = every.nil? && defined?(::Fugit) && schedule && ::Fugit.parse_cronish(schedule.to_s)
      return [name, nil] unless every || parsed

      if (every || parsed.rough_frequency) < 60
        client.say(:warn, "#{name} runs more often than once a minute, so it gets no heartbeat", [:schedule, name])
        return nil
      end
      return [name, { "name" => name, "interval_seconds" => every }] if every

      zone = parsed.zone&.to_s
      fields = parsed.to_cron_s.delete_suffix(" #{zone}").split
      fields.shift if fields.size == 6 # the seconds field
      [name, { "name" => name, "schedule" => fields.join(" "), "timezone" => zone }.compact]
    rescue StandardError
      nil
    end

    def call(name, fallback, *args, &block)
      return @client.public_send(name, *args, &block) if @client

      unless @warned
        @warned = true
        default_logger.warn("[tasalio] Tasalio.#{name} was called before Tasalio.init; it did nothing")
      end
      fallback
    end

    # Each integration on its own: one that cannot patch its global is skipped with a log, the rest still install.
    def install(client)
      return unless client.active?

      steps = {
        "net_http" => -> { Net::HTTP.prepend(NetHTTP) },
        "uncaught" => -> { at_exit { exit_handler } },
        "rake" => -> { defined?(::Rake::Application) && ::Rake::Application.prepend(RakeTask) },
        "warden" => -> { defined?(::Warden::Manager) && ::Warden::Manager.after_set_user { |user, *| warden_user(user) } },
        "sidekiq" => -> { defined?(::Sidekiq) && require_relative("tasalio/sidekiq") && Tasalio::Sidekiq.install },
        "resque" => -> { defined?(::Resque::Job) && require_relative("tasalio/resque") && Tasalio::Resque.install },
        "otel" => -> { defined?(::OpenTelemetry::SDK) && require_relative("tasalio/otel") && Tasalio::OTel.install(client) }
      }
      steps.each { |name, step| setup(client, name, step) if integration?(name) }
      client.options[:integrations].each do |i|
        setup(client, i.respond_to?(:name) ? i.name : i.class, -> { i.setup(client) }) if i.respond_to?(:setup)
      end
    end

    def setup(client, name, step)
      step.call
    rescue StandardError, ScriptError => e
      client.say(:warn, "the #{name} integration could not be installed: #{e.class}: #{Tasalio::Errors.message(e)}", :"integration_#{name}")
    end

    # The user Warden (Devise) loaded for this request, so nothing is fetched that the app did not ask for.
    def warden_user(user)
      scope = @client&.scope
      scope.user_id ||= Normalize.id(user.id) if scope&.env && user.respond_to?(:id)
    rescue StandardError
      nil
    end

    # An uncaught exception reaches here as $!: report it, flush (errors first), then let the process die as it would
    # have. SIGTERM and SIGINT arrive the same way when the app traps neither: Ruby runs this, then dies by the
    # signal, so no handler of ours is installed. handle_signals: false leaves the queue unsent on a signal.
    def exit_handler
      client = @client or return
      error = $!
      return if error.is_a?(SignalException) && !client.options[:handle_signals]

      if error && !error.is_a?(SystemExit) && !error.is_a?(SignalException)
        client.capture_exception(error, mechanism: { "type" => "uncaught", "handled" => false })
      end
      client.finish_runs
      client.close
    end
  end

  # Rake rescues a failing task and exits 1, which at_exit sees only as SystemExit.
  module RakeTask
    def display_error_message(error)
      unless error.is_a?(SignalException)
        Tasalio.client&.capture_exception(error, "mechanism" => { "type" => "uncaught", "handled" => false },
                                                 "tags" => { "rake.task" => top_level_tasks.join(" ") })
      end
      super
    end
  end

  # Puma, Unicorn, Sidekiq swarm and anything else that forks: the child starts its own sender with an empty queue.
  module ForkHook
    def _fork
      pid = super
      Tasalio.client&.after_fork if pid.zero?
      pid
    end
  end
  Process.singleton_class.prepend(ForkHook)

  # exit! runs no at_exit hook and no ensure: a heartbeat run it ends sends its code first.
  module ExitHook
    private

    def exit!(status = false)
      Tasalio.client&.exiting(status)
      super
    end
  end
  Kernel.prepend(ExitHook)
  [Kernel, Process].each { |m| m.singleton_class.prepend(Module.new { include ExitHook; public :exit! }) }
end

require_relative "tasalio/rails" if defined?(::Rails::Railtie)
