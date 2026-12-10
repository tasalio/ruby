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
            # The Solid Queue recurring tasks (config/recurring.yml) or sidekiq-cron jobs that get a heartbeat, created
            # from their own schedule; true takes the task's name as the handle. heartbeats: :all is every one:
            # heartbeats: { "nightly_cleanup" => true },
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
