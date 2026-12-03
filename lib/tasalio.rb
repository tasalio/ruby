# frozen_string_literal: true

require "logger"
require "net/http"
require "uri"
require_relative "tasalio/version"
require_relative "tasalio/normalize"
require_relative "tasalio/scope"
require_relative "tasalio/errors"
require_relative "tasalio/tracing"
require_relative "tasalio/logger"
require_relative "tasalio/transport"
require_relative "tasalio/client"
require_relative "tasalio/middleware"

module Tasalio
  DEFAULT_INTEGRATIONS = %w[net_http uncaught sidekiq sidekiq_cron otel rails active_job solid_queue rails_logger
                            notifications].freeze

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
      if @client
        @client.say(:warn, "Tasalio.init was called twice; the first client is kept", :init_twice)
        return @client
      end
      @client = Client.new(options, defaults)
      install(@client)
      @client
    rescue StandardError => e
      default_logger.error("[tasalio] init failed: #{e.class}: #{e.message}")
      @client
    end

    def integration?(name)
      opts = @client&.options or return false
      opts[:default_integrations] && !opts[:disabled_integrations].map(&:to_s).include?(name)
    end

    # Marks jobs enqueued in the block as runs of the named heartbeat (a Solid Queue task key, a sidekiq-cron name).
    def scheduled(name)
      return yield unless @client&.options&.dig(:heartbeats)&.key?(name.to_s)

      previous = Fiber[:tasalio_heartbeat]
      Fiber[:tasalio_heartbeat] = name.to_s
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

    def logger
      @client&.logger || (@inert_logger ||= ::Logger.new(nil))
    end

    private

    def call(name, fallback, *args, &block)
      return @client.public_send(name, *args, &block) if @client

      unless @warned
        @warned = true
        default_logger.warn("[tasalio] Tasalio.#{name} was called before Tasalio.init; it did nothing")
      end
      fallback
    end

    def install(client)
      return unless client.active?

      opts = client.options
      names = DEFAULT_INTEGRATIONS.select { |n| integration?(n) }
      Net::HTTP.prepend(NetHTTP) if names.include?("net_http")
      at_exit { exit_handler } if names.include?("uncaught")
      require_relative "tasalio/sidekiq" if names.include?("sidekiq") && defined?(::Sidekiq)
      Tasalio::Sidekiq.install if defined?(Tasalio::Sidekiq)
      require_relative "tasalio/otel" if names.include?("otel") && defined?(::OpenTelemetry::SDK)
      Tasalio::OTel.install(client) if defined?(Tasalio::OTel)
      opts[:integrations].each do |integration|
        integration.setup(client) if integration.respond_to?(:setup)
      rescue StandardError => e
        client.say(:warn, "integration #{integration.class} failed to set up: #{e.class}", :"integration_#{integration.class}")
      end
    rescue StandardError, FrozenError => e
      client.say(:warn, "an integration could not be installed: #{e.class}: #{e.message}", :install)
    end

    # An uncaught exception reaches here as $!: report it, flush, then let the process die as it would have.
    def exit_handler
      error = $!
      if error && !error.is_a?(SystemExit) && !error.is_a?(SignalException)
        @client&.capture_exception(error, mechanism: { "type" => "uncaught", "handled" => false })
      end
      @client&.close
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
end

require_relative "tasalio/rails" if defined?(::Rails::Railtie)
