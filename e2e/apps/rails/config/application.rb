# frozen_string_literal: true

require_relative "boot"
require "rails"
require "active_record/railtie"
require "active_job/railtie"
require "action_controller/railtie"
Bundler.require(*Rails.groups)

module E2eShop
  class Application < Rails::Application
    config.load_defaults 8.1
    config.eager_load = true
    config.active_job.queue_adapter = :solid_queue
    config.secret_key_base = "e2e" * 32
    config.hosts.clear
    config.logger = ActiveSupport::TaggedLogging.logger($stdout)
    config.log_level = :info
    config.middleware.use Warden::Manager do |manager|
      manager.default_strategies :header
      manager.failure_app = ->(_env) { [401, {}, ["unauthorized"]] }
    end
  end
end

Warden::Strategies.add(:header) do
  def valid? = env["HTTP_X_USER_ID"].present?
  def authenticate! = success!(Struct.new(:id).new(env["HTTP_X_USER_ID"]))
end
