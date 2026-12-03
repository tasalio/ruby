# frozen_string_literal: true

class HeartbeatJob < ActiveJob::Base
  def perform
    Rails.logger.info("recurring heartbeat ran")
  end
end
