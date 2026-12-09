# Changelog

## 0.1.1

### Behaviour

- Errors carry only the accept, accept-language, content-length, content-type, host, referer and user-agent request headers. With `send_default_pii` every header is sent, and any whose name holds auth, key, token, secret, signature, cookie or the like is `[Filtered]`. Before, an app's own secret headers (`X-Tasalio-Key`, signature headers) and visitor IPs (`X-Forwarded-For`, `CF-Connecting-IP`) left with every error.
- A request span's `url.path` and name, and an error's request URL, carry the route template, else the path with ids, emails and tokens reduced to `*`. Net::HTTP span URLs and the referer lose their query and are reduced the same way.
- Implements Tasalio SDK spec 1.3.0.

## 0.1.0

### Behaviour

- First release, implementing Tasalio SDK spec 1.0.0: errors, events, identity and traits, OTLP logs and traces, heartbeats.
- Rails 7.2 to 8.1 through a Railtie: `Rails.error`, Warden and Devise users, ActiveJob, Solid Queue recurring tasks, `Rails.logger` broadcast, SQL, view and cache spans, `rails g tasalio:install`, `rails tasalio:test`.
- Rack middleware for Sinatra and other Rack apps; Sidekiq and sidekiq-cron; an existing OpenTelemetry SDK is kept.
- ActionCable channels and failed rake tasks are reported; Sidekiq jobs once each, with `sidekiq_report_after_retries`.
- Heartbeat pings are queued, so a job never waits on Tasalio.
- Ruby 3.2 to 4.0, Rails 7.2 to 8.1, Sidekiq 7 and 8; the `logger` gem is declared for Ruby 4.0.
