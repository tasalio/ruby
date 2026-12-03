# frozen_string_literal: true

class CronWorker
  include Sidekiq::Job

  def perform = Tasalio.logger.info("sidekiq-cron ran")
end
