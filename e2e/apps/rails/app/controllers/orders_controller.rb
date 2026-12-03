# frozen_string_literal: true

class OrdersController < ActionController::Base
  def show
    request.env["warden"].authenticate(:header)
    Tasalio.track("order_viewed", order_id: params[:id])
    Rails.logger.info("order #{params[:id]} viewed")
    ActiveRecord::Base.connection.select_value("SELECT count(*) FROM solid_queue_jobs WHERE queue_name = 'nowhere'")
    Net::HTTP.get(URI("#{ENV.fetch("TASALIO_HOST")}/v1/health"))
    ReceiptJob.perform_later(params[:id])
    AuditWorker.perform_async(params[:id])
    render plain: "order #{params[:id]}"
  end

  def boom
    raise "boom from a controller"
  end
end
