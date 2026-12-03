# Tasalio: errors, events, logs, traces and heartbeats. Every option: https://github.com/tasalio/ruby#options
# The project's secret key (tsl_sk_...) comes from TASALIO_KEY, or from bin/rails credentials:edit:
#   tasalio:
#     key: tsl_sk_...
Tasalio.init(
  key: ENV["TASALIO_KEY"] || Rails.application.credentials.dig(:tasalio, :key),
  enabled: !Rails.env.test?,
  # Solid Queue recurring task keys (config/recurring.yml) or sidekiq-cron job names, to heartbeat tokens:
  heartbeats: { "e2e_heartbeat" => "tok-rails", "e2e_cron" => "tok-sidekiq" },
  # Your own hosts that receive traceparent and baggage:
  trace_propagation_targets: [URI(ENV.fetch("TASALIO_HOST", "https://in.tasalio.com")).host],
)
