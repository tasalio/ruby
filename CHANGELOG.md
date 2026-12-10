# Changelog

## 0.2.1

### Behaviour

- Trait values under a key on the built-in list or `redacted_keys` are `[Filtered]`, and tags and span attributes, those of an existing OpenTelemetry setup included, are filtered like error context. Before, all three were sent as given.
- `redacted_keys` takes Regexps, matched against the key. Rails `filter_parameters` entries match as Rails matches them: a name anywhere in the key, case-insensitive (`:passw` filters `password`, `:_key` filters `api_key`), a dotted name such as `"user.ssn"` against the nested path, and Regexps too. Before, Regexp entries were dropped and names matched only whole words, so those params were sent.
- `check_in` sends `fail` for an exit code outside 0–255 and for any other number; before, `-1` went as `0`, a success. It also takes a `Process::Status` (`$?`): its exit code, or `fail` when a signal killed the process.
- One deadline covers each request to ingest, gzip included. Before, it applied to each socket read, so an ingest answering a byte at a time held the sender far past `request_timeout_ms`.
- The client keeps one connection to ingest instead of opening a new TCP and TLS connection for every request. A kept connection reset before any answer is retried once on a new one. `close` closes it after the final flush.

## 0.2.0

### Behaviour

- Breaking: the key is sent as `Authorization: Bearer <key>` instead of `X-Tasalio-Key`, on every request to ingest; heartbeat pings still carry no key.
- Errors carry only the accept, accept-language, content-length, content-type, host, referer and user-agent request headers. With `send_default_pii` every header is sent, and any whose name holds auth, key, token, secret, signature, cookie or the like is `[Filtered]`. Before, an app's own secret headers (`X-Shopify-Access-Token`, signature headers) and visitor IPs (`X-Forwarded-For`, `CF-Connecting-IP`) left with every error.
- A request span's `url.path` and an error's request URL carry the route template, else the path with ids, emails and tokens reduced to `*`; a request with no route is named by its method alone. Net::HTTP span URLs and the referer lose their query and are reduced the same way.
- Implements Tasalio SDK spec 1.4.0.

## 0.1.0

### Behaviour

- First release, implementing Tasalio SDK spec 1.0.0: errors, events, identity and traits, OTLP logs and traces, heartbeats.
- Rails 7.2 to 8.1 through a Railtie: `Rails.error`, Warden and Devise users, ActiveJob, Solid Queue recurring tasks, `Rails.logger` broadcast, SQL, view and cache spans, `rails g tasalio:install`, `rails tasalio:test`.
- Rack middleware for Sinatra and other Rack apps; Sidekiq and sidekiq-cron; an existing OpenTelemetry SDK is kept.
- ActionCable channels and failed rake tasks are reported; Sidekiq jobs once each, with `sidekiq_report_after_retries`.
- Heartbeat pings are queued, so a job never waits on Tasalio.
- Ruby 3.2 to 4.0, Rails 7.2 to 8.1, Sidekiq 7 and 8; the `logger` gem is declared for Ruby 4.0.
