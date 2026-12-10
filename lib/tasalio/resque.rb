# frozen_string_literal: true

module Tasalio
  # Resque: the enqueuing scope's trace and identity ride in the payload; each run gets a fresh scope from them, a
  # CONSUMER span, and its failure captured. The worker's child leaves through exit!, which runs no exit hook, so
  # every job is followed by a flush on its own thread. ActiveJob jobs are left to the ActiveJob integration.
  module Resque
    ACTIVE_JOB = "ActiveJob::QueueAdapters::ResqueAdapter::JobWrapper"

    module Push
      def push(queue, item)
        meta = Tasalio.client&.propagation
        item = item.merge("tasalio" => meta) if Hash === item && meta && !meta.empty?
        super
      end
    end

    module Job
      def perform
        client = Tasalio.client
        return super unless client&.active?

        name = payload["class"].to_s
        begin
          return super if name == ACTIVE_JOB

          client.job(name, "resque", queue.to_s, payload["tasalio"], { "class" => name, "queue" => queue.to_s }) { super }
        ensure
          client.flush
        end
      end
    end

    def self.install
      return if @installed

      @installed = true
      ::Resque.singleton_class.prepend(Push)
      ::Resque::Job.prepend(Job)
    end
  end
end
