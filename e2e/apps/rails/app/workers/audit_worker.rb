# frozen_string_literal: true

class AuditWorker
  include Sidekiq::Job

  def perform(id)
    Tasalio.logger.info("audited order #{id}")
    raise "audit failed for #{id}" if id == "13"
  end
end
