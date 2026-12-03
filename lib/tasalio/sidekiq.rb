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

        client.job(job["class"], "sidekiq", queue, job["tasalio"], &block)
      end
    end

    module CronJob
      def enqueue!(*)
        Tasalio.scheduled(name) { super }
      end
    end

    def self.install
      return if @installed

      @installed = true
      ::Sidekiq.configure_server do |config|
        config.client_middleware { |chain| chain.add ClientMiddleware }
        config.server_middleware { |chain| chain.add ServerMiddleware }
      end
      ::Sidekiq.configure_client { |config| config.client_middleware { |chain| chain.add ClientMiddleware } }
      ::Sidekiq::Cron::Job.prepend(CronJob) if Tasalio.integration?("sidekiq_cron") && defined?(::Sidekiq::Cron::Job)
    end
  end
end
