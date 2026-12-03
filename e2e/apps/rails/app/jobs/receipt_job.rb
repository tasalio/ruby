# frozen_string_literal: true

class ReceiptJob < ActiveJob::Base
  def perform(id)
    Rails.logger.info("receipt for order #{id}")
    raise "receipt failed for #{id}" if id == "13"
  end
end
