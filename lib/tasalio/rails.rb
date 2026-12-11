# frozen_string_literal: true

require "active_support/parameter_filter"

module Tasalio
  module Rails
    # Rails.error is the main capture path: requests, ActiveJob (Solid Queue, GoodJob) and runner report through it.
    class ErrorSubscriber
      def report(error, handled:, severity:, context:, source: nil)
        client = Tasalio.client
        return unless client&.active?
        return if handled && source.to_s.end_with?("cache_store.active_support")
        return if source == "application.action_dispatch" && client.noise?(error)

        # Sidekiq's retrier re-raises a job's error as Handled, which its executor reports: the job hook already has it.
        if defined?(::Sidekiq::JobRetry::Handled) && error.is_a?(::Sidekiq::JobRetry::Handled)
          return if error.is_a?(::Sidekiq::JobRetry::Skip) || error.cause.nil?

          error = error.cause
        end
        context = (context || {}).select { |_, v| Client::PLAIN.any? { |c| c === v } }
        client.capture_exception(error, "level" => severity.to_s, "context" => context, "tags" => { "rails.source" => source },
                                        "mechanism" => { "type" => "framework", "handled" => handled })
      end
    end

    # The request's trace and identity ride in the job's own serialisation; the job runs in a scope built from them.
    module ActiveJob
      def serialize
        meta = Tasalio.client&.propagation
        meta.nil? || meta.empty? ? super : super.merge("tasalio" => meta)
      end

      def deserialize(job_data)
        super
        @tasalio = job_data["tasalio"]
      end

      def perform_now
        client = Tasalio.client
        return super unless client&.active?

        context = { "class" => self.class.name, "id" => job_id, "queue" => queue_name, "executions" => executions.to_i + 1 }
        client.job(self.class.name, "active_job", queue_name, @tasalio, context) { super }
      end
    end

    # ActionCable logs and swallows what a channel raises: each subscribe, unsubscribe and action gets a scope from
    # the connection's request, and its error is captured.
    module CableChannel
      def subscribe_to_channel = Rails.cable(self, "subscribe") { super }
      def unsubscribe_from_channel = Rails.cable(self, "unsubscribe") { super }
      def perform_action(data) = Rails.cable(self, Hash === data ? data["action"] : nil) { super }
    end

    def self.cable(channel, action)
      client = Tasalio.client
      return yield unless client&.active?

      scope = begin
        env = channel.connection.env
        client.scope_from_request(env).tap do |s|
          s.env = env
          s.set_context("action_cable", "channel" => channel.class.name, "action" => action.to_s)
        end
      rescue StandardError
        nil
      end
      client.with_scope(scope) do
        yield
      rescue Exception => e # rubocop:disable Lint/RescueException
        client.capture_exception(e, "mechanism" => { "type" => "framework", "handled" => false }) unless e.is_a?(SignalException)
        raise
      ensure
        scope&.ended = true
      end
    end

    module SolidQueueTask
      def enqueue(at:)
        Tasalio.scheduled(key, schedule) { super }
      end
    end

    module Notifications
      DB = { "sqlite" => "sqlite", "postgresql" => "postgresql", "postgis" => "postgresql", "mysql2" => "mysql",
             "trilogy" => "mysql", "mysql" => "mysql" }.freeze

      module_function

      # The subscribers, so a test can remove them. None when nothing would become a span: each costs every event.
      def subscribe(client)
        return [] unless client.traced?

        subscribers = [on(client, "sql.active_record") do |e|
          p = e.payload
          next if p[:name] == "SCHEMA" || p[:cached]

          sql = p[:sql]
          op = sql[/\A\s*(\w+)/, 1]&.upcase if String === sql
          adapter = p[:connection].respond_to?(:adapter_name) ? p[:connection].adapter_name.downcase : nil
          span(client, e, p[:name] || op || "SQL", :client,
               "db.system.name" => DB.fetch(adapter, adapter), "db.operation.name" => op,
               "db.query.text" => Normalize.sql(sql, quoted: DB[adapter] == "mysql"))
        end]
        %w[render_template.action_view render_partial.action_view render_collection.action_view].each do |name|
          subscribers << on(client, name) do |e|
            file = e.payload[:identifier].to_s.delete_prefix("#{Tasalio.root}/")
            span(client, e, "#{name.split(".").first.tr("_", " ")} #{file}", :internal, "code.file.path" => file)
          end
        end
        %w[cache_read.active_support cache_write.active_support cache_fetch_hit.active_support].each do |name|
          subscribers << on(client, name) { |e| span(client, e, name.delete_suffix(".active_support"), :internal, "cache.hit" => e.payload[:hit]) }
        end
        subscribers
      end

      def on(client, name)
        ActiveSupport::Notifications.subscribe(name) do |event|
          yield event if client.sampled_span?
        rescue StandardError
          nil
        end
      end

      def span(client, event, name, kind, attributes)
        client.notification_span(name, kind, event.duration / 1000.0, attributes.compact)
      end
    end

    # filter_parameters as Rails reads them: a string or symbol is a case-insensitive substring, a Regexp a pattern, and
    # a Proc is skipped.
    def self.filters(list) = ActiveSupport::ParameterFilter.precompile_filters(list).grep(Regexp)

    def self.install(client)
      ::Rails.error.subscribe(ErrorSubscriber.new) if Tasalio.integration?("rails")
      client.redact.add(filters(::Rails.application.config.filter_parameters))
      ActiveSupport.on_load(:active_job) { prepend Tasalio::Rails::ActiveJob } if Tasalio.integration?("active_job")
      ActiveSupport.on_load(:action_cable_channel) { prepend Tasalio::Rails::CableChannel } if Tasalio.integration?("action_cable")
      if Tasalio.integration?("solid_queue") && defined?(::SolidQueue::RecurringTask)
        # The app is loaded by now, so the task autoloads as any constant; a code reload brings a new class.
        task = -> { ::SolidQueue::RecurringTask.prepend(Tasalio::Rails::SolidQueueTask) }
        task.call
        ::Rails.application.reloader.to_prepare(&task)
      end
      Notifications.subscribe(client) if Tasalio.integration?("notifications")
      if Tasalio.integration?("rails_logger")
        if ::Rails.logger.respond_to?(:broadcast_to)
          ::Rails.logger.broadcast_to(client.logger)
        else
          client.debug("Rails.logger (#{::Rails.logger.class}) cannot broadcast, so Rails logs are not sent; add Tasalio.logger to your logger")
        end
      end
    rescue StandardError => e
      client.say(:warn, "the Rails integration could not be installed: #{e.class}: #{Tasalio::Errors.message(e)}", :rails)
    end

    class Railtie < ::Rails::Railtie
      initializer "tasalio.defaults", before: :load_config_initializers do |app|
        Tasalio.root = ::Rails.root.to_s
        Tasalio.defaults.merge!(environment: ::Rails.env.to_s, logger: ::Rails.logger,
                                service: app.class.module_parent_name.to_s.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase)
      end

      initializer "tasalio.middleware" do |app|
        app.config.middleware.insert(0, Tasalio::Middleware)
      end

      config.after_initialize do |app|
        unless Tasalio.client
          key = begin
            app.credentials.dig(:tasalio, :key)
          rescue StandardError
            nil
          end
          Tasalio.init(ENV["TASALIO_KEY"].to_s.empty? && key ? { key: key } : {})
        end
        Tasalio::Rails.install(Tasalio.client) if Tasalio.client&.active?
      end

      rake_tasks { load File.expand_path("tasks.rake", __dir__) }
    end
  end
end
