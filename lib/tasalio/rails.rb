# frozen_string_literal: true

module Tasalio
  module Rails
    # Rails.error is the main capture path: requests, ActiveJob (Solid Queue, GoodJob) and runner report through it.
    class ErrorSubscriber
      PLAIN = [String, Symbol, Numeric, TrueClass, FalseClass, NilClass, Hash, Array].freeze

      def report(error, handled:, severity:, context:, source: nil)
        client = Tasalio.client
        return unless client&.active?
        return if (handled && source.to_s.end_with?("cache_store.active_support")) || client.noise?(error)

        context = (context || {}).select { |_, v| PLAIN.any? { |c| c === v } }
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

        client.job(self.class.name, "active_job", queue_name, @tasalio) { super }
      end
    end

    module SolidQueueTask
      def enqueue(at:)
        Tasalio.scheduled(key) { super }
      end
    end

    module Notifications
      DB = { "sqlite" => "sqlite", "postgresql" => "postgresql", "postgis" => "postgresql", "mysql2" => "mysql",
             "trilogy" => "mysql", "mysql" => "mysql" }.freeze
      LITERALS = /'(?:[^']|'')*'|(?<![\w$.])\d+(?:\.\d+)?/

      module_function

      def subscribe(client)
        on("sql.active_record") do |e|
          p = e.payload
          next if p[:name] == "SCHEMA" || p[:cached]

          sql = p[:sql].to_s
          op = sql[/\A\s*(\w+)/, 1]&.upcase
          adapter = p[:connection].respond_to?(:adapter_name) ? p[:connection].adapter_name.downcase : nil
          span(client, e, p[:name] || op || "SQL", :client,
               "db.system.name" => DB.fetch(adapter, adapter), "db.operation.name" => op,
               "db.query.text" => Normalize.text(sql.gsub(LITERALS, "?"), 2048))
        end
        %w[render_template.action_view render_partial.action_view render_collection.action_view].each do |name|
          on(name) do |e|
            file = e.payload[:identifier].to_s.delete_prefix("#{Tasalio.root}/")
            span(client, e, "#{name.split(".").first.tr("_", " ")} #{file}", :internal, "code.filepath" => file)
          end
        end
        %w[cache_read.active_support cache_write.active_support cache_fetch_hit.active_support].each do |name|
          on(name) { |e| span(client, e, name.delete_suffix(".active_support"), :internal, "cache.hit" => e.payload[:hit]) }
        end
      end

      def on(name, &block)
        ActiveSupport::Notifications.subscribe(name) do |event|
          block.call(event)
        rescue StandardError
          nil
        end
      end

      def span(client, event, name, kind, attributes)
        client.notification_span(name, kind, Tasalio.nanos - (event.duration * 1_000_000).to_i, attributes.compact)
      end
    end

    def self.install(client)
      ::Rails.error.subscribe(ErrorSubscriber.new) if Tasalio.integration?("rails")
      ActiveSupport.on_load(:active_job) { prepend Tasalio::Rails::ActiveJob } if Tasalio.integration?("active_job")
      if Tasalio.integration?("solid_queue")
        ActiveSupport.on_load(:solid_queue_record) { SolidQueue::RecurringTask.prepend(Tasalio::Rails::SolidQueueTask) }
      end
      Notifications.subscribe(client) if Tasalio.integration?("notifications")
      if Tasalio.integration?("rails_logger") && ::Rails.logger.respond_to?(:broadcast_to)
        client.logger.level = [::Rails.logger.level, ::Logger::INFO].max
        ::Rails.logger.broadcast_to(client.logger)
      end
    rescue StandardError => e
      client.say(:warn, "the Rails integration could not be installed: #{e.class}: #{e.message}", :rails)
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
