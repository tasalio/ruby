# frozen_string_literal: true

module Tasalio
  # Sidekiq: the enqueuing scope's trace and identity ride in the job hash; each run gets a fresh scope from them,
  # a CONSUMER span, and its failure captured. ActiveJob jobs are left to the ActiveJob integration.
  module Sidekiq
    class ClientMiddleware
      def call(_worker, job, _queue, _redis)
        meta = Tasalio.client&.propagation
        job["tasalio"] ||= meta if meta && !meta.empty?
        yield
      end
    end

    class ServerMiddleware
      def call(_worker, job, queue, &block)
        client = Tasalio.client
        return yield if !client&.active? || job.key?("wrapped")

        context = { "class" => job["class"], "id" => job["jid"], "queue" => queue, "retry_count" => job["retry_count"] }.compact
        client.job(job["class"], "sidekiq", queue, job["tasalio"], context, quiet: retried?(client, job), &block)
      end

      # With sidekiq_report_after_retries, only the last attempt reports.
      def retried?(client, job)
        return false unless client.options[:sidekiq_report_after_retries]

        limit = job["retry"] == true ? (::Sidekiq.default_configuration[:max_retries] || 25) : job["retry"]
        Integer === limit && limit.positive? && (job["retry_count"] || -1) < limit - 1
      rescue StandardError
        false
      end
    end

    # What Sidekiq rescues outside our middleware: a fetch, a middleware ahead of ours, its own threads. A job's error
    # is already captured, and so is not sent twice.
    ERROR_HANDLER = lambda do |error, context = {}, *|
      Tasalio.client&.capture_exception(error, "mechanism" => { "type" => "job", "handled" => false },
                                               "tags" => { "sidekiq.context" => (context[:context] if Hash === context) }.compact)
    end

    # sidekiq-cron 1.x calls enque!, 2.x enqueue!. Each run checks in under the job's name, with its cron line.
    module CronJob
      def enque!(...) = Tasalio.scheduled(name, cron) { super }
      def enqueue!(...) = Tasalio.scheduled(name, cron) { super }
    end

    def self.install
      return if @installed

      @installed = true
      ::Sidekiq.configure_server do |config|
        config.client_middleware { |chain| chain.add ClientMiddleware }
        config.server_middleware { |chain| chain.add ServerMiddleware }
        config.error_handlers << ERROR_HANDLER
      end
      ::Sidekiq.configure_client { |config| config.client_middleware { |chain| chain.add ClientMiddleware } }
      ::Sidekiq::Cron::Job.prepend(CronJob) if Tasalio.integration?("sidekiq_cron") && defined?(::Sidekiq::Cron::Job)
    end
  end
end
