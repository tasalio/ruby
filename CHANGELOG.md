# Changelog

## Unreleased

### Behaviour

- Events carry the trace and span of the request or job they were made in, as `trace_id` and `span_id`.
- Outgoing requests: a `traceparent` the app set is kept; a `baggage` the app set keeps its members and gains the `tasalio.*` ones once, percent-encoded; no identity sends no `baggage`. Repeated incoming `baggage` and `cookie` headers are joined.
- A `403` from `/v1/logs` or `/v1/traces` holds logs and spans for an hour instead of dropping them. A `401` or `403` without ingest's JSON body is a network failure, and after a refusal that stops sending nothing new is taken.
- `/v1/config` is read again once its `max-age` passes, and a config that lifts a restriction gives back the code's own value.
- `Basic` credentials of letters only and passwords in URLs with an empty user or an `@` are `[Filtered]`.
- A thread that first ran in a request, or in a thread started there, drops that request's identity and span once it ends. Anonymous requests are no longer deduplicated as one actor.
- A 500 raised while handling a not-found is reported; only a request's own 4xx error is skipped, never a job's. Rails' `action_dispatch.exception` is read on a 500. Sidekiq's `error_handlers` report what it rescues outside a job.
- `exit!` flushes the queue. `client.monitor` is `with_heartbeat`. A binary id is read as UTF-8 or refused, an environment value with invalid bytes no longer turns off literal filtering, `before_track`'s context is filtered, and `in_app` no longer matches a sibling of the app's directory or Ruby's own library.
- Solid Queue recurring tasks are hooked once the app is loaded, and ActiveSupport notifications are subscribed to only when spans are sent.
- Implements Tasalio SDK spec 1.6.0.

## 0.3.1

### Behaviour

- `url.path` and `http.target` on any span, an existing OpenTelemetry setup's included, are reduced like a request path, so a token in a path segment or a query is not sent. `url.query` passes the value patterns, so `token=…` and a card number become `[Filtered]` and the rest of the query stays; before, the whole value was `[Filtered]`.

## 0.3.0

### Behaviour

- Heartbeats are checked in by handle: `check_in("nightly-sync", status)` posts to `/v1/check-ins` with the secret key, and `monitor:` creates or updates the heartbeat from code. `with_heartbeat` runs its block as a unit of work, tags the error it captures with the handle and the run, sends the exit code of an `exit` inside it, and fails a run still open when the process ends. New: `start_heartbeat(handle)` for a worker that runs for good, with `tick` and `stop`. A token of 32 hex characters still pings its own route.
- `heartbeats: { task => … }` names the Solid Queue recurring tasks and sidekiq-cron jobs that check in, as before. The value is `true` for a handle made from the task's own name, a handle, or a token as in 0.2; a named job sends its schedule and timezone on `start`, which creates or updates its heartbeat. `heartbeats: :all`, or `TASALIO_HEARTBEATS=all`, gives every scheduled job one, except those that run more often than once a minute, and is off in development like the default. `Tasalio.scheduled` takes an interval in seconds as well as a cron line, and an interval goes as `interval_seconds`: a number or a duration given as `monitor`'s `schedule` is sent that way too, never as a number in `schedule`. `heartbeats: false` sends no check-in at all.
- Breaking: heartbeats are off when `environment` is `development`, `dev`, `local`, `test` or `testing`. `heartbeats: true` sends them there.
- A failed ping is tried twice more, 1 s and 2 s later, before the next one goes, so a start never lands after its finish. At most 100 pings wait, and the newest is dropped past that. After a `404` a handle or token is left alone for the life of the process. Before, a failed ping was dropped.
- Anything shaped like a secret is `[Filtered]` in every string the SDK sends: private keys, passwords in URLs, secret query parameters and assignments, JWTs, vendor API keys, `Bearer` and `Basic` values, card numbers and IBANs that pass their checksum, the SDK's own key, the strings in `redact_values`, and with `redact_env_values` (on) the values of environment variables with secret names, never `PWD` or `OLDPWD`. Before, only values under listed keys were.
- Filtering runs after the `before_*` hooks and before strings are cut, on errors, source lines, breadcrumbs, logs, spans, event properties, traits and heartbeat output. Before, a hook saw filtered data and could put a secret back, and a secret cut in half by a limit was sent.
- The SDK calls none of an app's methods while copying a value: an object that is not plain data is sent as `[ClassName]`. Before, `to_s` was called on it.
- SQL on spans has every literal masked whatever instrumentation made the span, and `url.full` on any span is reduced like a request URL.
- Logs and spans have queues of their own. `max_queue_size` is 10,000 (was 1,000) and `max_queue_bytes` 16 MiB: at either the oldest span goes first, then the oldest log, event and trait update, an error last, and a log or span never pushes out an event or an error. `max_batch_size` (1,000) caps a request and is halved after a timeout or a connection reset, not after a refused connection.
- `408` is retried like `503`, and either one without `Retry-After` waits at least 10 s, a local wait an explicit `flush` lifts. A redirect stops sending whatever its body, and a redirected check-in is not tried again. A batch that got no answer is tried again on the sender's next pass rather than within the same flush. An HTML page with a success status (a captive portal, a proxy's sign-in page) is a network failure: the queue is kept and sending waits five minutes. `Retry-After` and rate-limit waits are held to an hour.
- Batches carry `sent_at`. `track` and `capture_*` take `event_id:` and `timestamp:`, so a caller's own retry is deduplicated by the server.
- `SIGTERM` and `SIGINT` flush the queue within `shutdown_timeout_ms`, errors first, and the process then ends as it would have. `handle_signals: false` leaves it to the app.
- `log_level` (`info`) is the least severe log line sent, whatever level a broadcast logger is set to, and `max_logs_per_second` (1,000) drops the newest lines past it. `max_errors_per_minute` (100) does the same for one type and message. A log line built from an exception carries `exception.type`, `exception.message` and `exception.stacktrace`; a hash is sent as attributes.
- `source_context_lines` (5) sets the source lines sent around a frame, `request_headers` adds header names to the seven sent on errors, and `server_name` sets `host.name` on logs and spans and `$server_name` on events. Logs and spans carry `process.pid`.
- An exception that was never raised gets the stack of the place that captured it. A bot's request (a crawler, Tasalio's own uptime check) makes no span.
- New: a Resque adapter. Trace and identity ride in the payload, each job has its own scope and span, and what a job queued is sent before `perform` returns, because the worker's child leaves through `exit!`.
- On the same workloads as 0.2.1: `track` takes 4 µs (was 12), a repeated error 2 µs (was about 100), and a request through the middleware 15 µs and 6.6 KiB allocated (was 35 µs and 16 KiB). The README lists each number beside its budget, and CI fails a build whose allocations, counts or queue size pass their budget, and a pull request that goes 10% over the base branch's or twice its timings.
- Implements Tasalio SDK spec 1.5.0.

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
