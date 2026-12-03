# Changelog

## 0.1.0 (unreleased)

### Behaviour

- First release, implementing Tasalio SDK spec 1.0.0: errors, events, identity and traits, OTLP logs and traces, heartbeats.
- Rails 7.2 to 8.1 through a Railtie: `Rails.error`, Warden and Devise users, ActiveJob, Solid Queue recurring tasks, `Rails.logger` broadcast, SQL, view and cache spans, `rails g tasalio:install`, `rails tasalio:test`.
- Rack middleware for Sinatra and other Rack apps; Sidekiq and sidekiq-cron; an existing OpenTelemetry SDK is kept.
- ActionCable channels and failed rake tasks are reported; Sidekiq jobs once each, with `sidekiq_report_after_retries`.
- Heartbeat pings are queued, so a job never waits on Tasalio.
- Ruby 3.2 to 4.0, Rails 7.2 to 8.1, Sidekiq 7 and 8; the `logger` gem is declared for Ruby 4.0.
