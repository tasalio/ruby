# frozen_string_literal: true

require "rails/generators/base"

module Tasalio
  module Generators
    class InstallGenerator < ::Rails::Generators::Base
      desc "Creates config/initializers/tasalio.rb"

      def create_initializer
        create_file "config/initializers/tasalio.rb", <<~RUBY
          # Tasalio: errors, events, logs, traces and heartbeats. Every option: https://github.com/tasalio/ruby#options
          # The project's secret key (tsl_sk_...) comes from TASALIO_KEY, or from bin/rails credentials:edit:
          #   tasalio:
          #     key: tsl_sk_...
          Tasalio.init(
            key: ENV["TASALIO_KEY"].presence || Rails.application.credentials.dig(:tasalio, :key),
            enabled: !Rails.env.test?,
            # Solid Queue recurring tasks and sidekiq-cron jobs get a heartbeat each, except in development and test:
            # heartbeats: false,
            # Strings that must never leave the app, wherever they appear:
            # redact_values: [Rails.application.credentials.dig(:payments, :secret)],
            # Your own hosts that receive traceparent and baggage:
            # trace_propagation_targets: ["api.example.com"],
          )
        RUBY
      end
    end
  end
end
