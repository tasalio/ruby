<!-- tasalio:header -->
<p align="center">
  <a href="https://tasalio.com" target="_blank">
    <picture>
      <source srcset="https://raw.githubusercontent.com/tasalio/spec/main/readme/assets/logo-white.svg" media="(prefers-color-scheme: dark)" />
      <img src="https://raw.githubusercontent.com/tasalio/spec/main/readme/assets/logo.svg" alt="Tasalio" width="260" />
    </picture>
  </a>
</p>
<p align="center">Your whole product, run from your coding agent.</p>
<p align="center">
  <a href="https://github.com/tasalio/ruby/actions/workflows/ci.yml"><img src="https://github.com/tasalio/ruby/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/tasalio/ruby/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-0E9F5B" alt="MIT licence" /></a>
</p>

# What's Tasalio?

Tasalio is error tracking, session replay, logs, traces, product and web analytics, and uptime checks in one place, built for your coding agent to read and act on. Claude Code, Cursor or Codex connects to the [Tasalio MCP server](https://tasalio.com/docs/mcp), reads the errors, sessions, logs, traces and events of the same users, and writes the fix. After the release, Tasalio checks whether the error came back. Hosted in Gravelines, France.

<p align="center">
  <img src="https://raw.githubusercontent.com/tasalio/spec/main/readme/assets/errors.png" width="270" alt="An error with the line that broke" />
  <img src="https://raw.githubusercontent.com/tasalio/spec/main/readme/assets/logs.png" width="270" alt="Logs" />
  <img src="https://raw.githubusercontent.com/tasalio/spec/main/readme/assets/traces.png" width="270" alt="Traces" />
  <img src="https://raw.githubusercontent.com/tasalio/spec/main/readme/assets/web-analytics.png" width="270" alt="Web analytics" />
  <img src="https://raw.githubusercontent.com/tasalio/spec/main/readme/assets/overview.png" width="270" alt="A project at a glance" />
</p>

## Official Tasalio SDKs

- [JavaScript](https://github.com/tasalio/js): browser, React, Vue, Angular, Node.js, Next.js, Nuxt, SvelteKit, Astro, TanStack Start, React Router, Bun, Deno, Cloudflare Workers
- [React Native and Expo](https://github.com/tasalio/js/tree/main/packages/react-native): iOS, Android and the web
- [PHP](https://github.com/tasalio/php): Laravel, Symfony, plain PHP
- [Python](https://github.com/tasalio/python): Django, FastAPI, Flask, Celery
- [Ruby](https://github.com/tasalio/ruby): Rails, Sidekiq, Sinatra
- [Go](https://github.com/tasalio/go): net/http, Chi, Gin, Echo, Fiber
- [Rust](https://github.com/tasalio/rust): Axum, Actix, tower, tracing
- [Flutter](https://github.com/tasalio/flutter): iOS, Android, web and desktop
- [CLI and bundler plugins](https://github.com/tasalio/cli): Vite, webpack, Rollup, esbuild, Rspack, Turbopack, Metro
- [Coding agents](https://github.com/tasalio/agent): Claude Code, Cursor, Codex

# Official Tasalio SDK for Ruby and Rails
<!-- /tasalio:header -->

Errors, events, logs, traces and heartbeats from Ruby and Rails to [Tasalio](https://tasalio.com). Ruby 3.2+, Rails 7.2 to 8.1, Sidekiq 7+, Resque 3. Nothing to install beyond Ruby's own `logger` gem.

## Rails

```bash
bundle add tasalio
bin/rails g tasalio:install
```

Set the project's secret key (`tsl_sk_…`) in `TASALIO_KEY`, or under `tasalio: key:` in `bin/rails credentials:edit`. That is all: with the key alone the Railtie sends

- **errors** through `Rails.error` (requests, ActiveJob, Solid Queue, GoodJob, `rails runner`), ActionCable channels and failed rake tasks, once each, with the route, controller, action, user and anything you set with `Rails.error.set_context`. What Rails answers with a 4xx (`rescue_responses`) is not reported, nor an error caused by one. Your `filter_parameters` are filtered from errors, logs and spans.
- **the user** from Warden and Devise on every error, event, log and span, as soon as the request loads it (`authenticate_user!`, `current_user`); Tasalio never queries for it. For anything else, `Tasalio.set_user(current_user)` or `Tasalio.identify(user.id, email: user.email)`.
- **logs**: `Rails.logger` broadcasts to Tasalio as OTLP (`log_level` and above, `info` unless you change it), with the request's trace, user and request id. `Rails.logger.error(exception)` is also an error.
- **traces**: a span per request, per job, per `Net::HTTP` call, and per `sql.active_record` query (literals masked), view render and cache call.
- **jobs**: ActiveJob carries the request's trace and identity in its own serialisation; each job runs in its own scope with its class, id, queue and attempt on errors and its span; a failure that escapes the job (after `retry_on`) is captured once; the sender is woken after each job.
- **heartbeats** for the Solid Queue recurring tasks and sidekiq-cron jobs you name, created from their own schedule (below).

`rails tasalio:test` sends an error, an event, a log and a span and prints what the server answered.

### Heartbeats

A heartbeat is checked in by its handle, the name it has in Tasalio. Name the Solid Queue recurring tasks (`config/recurring.yml`) and sidekiq-cron jobs that should have one:

```ruby
Tasalio.init(heartbeats: { "nightly_cleanup" => true, "Weekly report" => "weekly-report" })
```

`true` takes the task's key or the job's name as the handle, lowercased, with anything but letters, digits, `_` and `-` made `-`; a string is the handle itself. Each run of a named job sends `start` with its own schedule and timezone, which creates the heartbeat the first time and updates it after, then `ok`, or `fail` with the error. No other job checks in, so none adds a heartbeat to your plan by surprise; `heartbeats: :all` (`TASALIO_HEARTBEATS=all`) gives every scheduled job one, and is off in development like the default. A job that runs more often than once a minute gets none, with one warning. Anything else (GoodJob cron, rake, a script):

```ruby
Tasalio.with_heartbeat("nightly-sync", monitor: { schedule: "0 3 * * *", timezone: "Europe/Amsterdam", grace: 10 }) { NightlySync.run }
Tasalio.check_in("nightly-sync", $?)             # an exit code or $?; "start", "ok" and "fail" also work
beat = Tasalio.start_heartbeat("queue-worker")   # ok now and every minute, for a worker that runs for good
loop { work; beat.tick }                         # once tick is used, a stuck loop goes silent
```

- `with_heartbeat` (also `monitor`) returns the block's value. It sends `ok` when the block leaves with `break`, `return` or `throw`, `fail` with the exit code on `exit 3`, and `fail` when it raises: the error is captured once, tagged with the handle and the run, and raised on. A run still open when the process ends is a `fail`.
- An exit code outside 0–255 or a process a signal killed is `fail`. `monitor` takes `name`, `schedule` (a cron string) or `interval_seconds`, `timezone` and `grace` (minutes); a number or a duration given as `schedule` (`3600`, `1.hour`) goes as `interval_seconds`. Without it the heartbeat must already exist. `Tasalio.scheduled(name, schedule) { enqueue }` marks a run of your own scheduler, with a cron line or an interval in seconds.
- Pings are queued for the background thread, in order, so a job never waits on Tasalio, even when it is down. One that fails is tried twice more, 1 s and 2 s later; at most 100 wait. After a `404` the handle is left alone until the process restarts.
- Heartbeats are off when `environment` is `development`, `dev`, `local`, `test` or `testing`, so a laptop never pages anyone; `heartbeats: true` sends them there, `false` turns them off everywhere. They need the secret key.
- A token from 0.2 (32 hex characters) still works wherever a handle goes, `heartbeats: { "task" => token }` included.

### Hotwire, Turbo and importmap

Page views, web vitals and replay come from the browser SDK, not this gem. Turbo Drive navigates with `history.pushState`, which the browser SDK follows, so each Turbo visit is a page view with no Turbo-specific code. An importmap app loads it with a script tag in `app/views/layouts/application.html.erb`, served from Tasalio's own host:

```erb
<script src="https://in.tasalio.com/sdk/<version>/tasalio.min.js" data-key="tsl_pk_…" integrity="sha384-…" crossorigin="anonymous" async></script>
```

Use the public key there (`tsl_pk_…`), never the secret one. The browser SDK writes the `tsl_did` and `tsl_ses` cookies and sends `baggage` on its own requests, so a server error, log or event belongs to the same visitor and session with no code here. Consent is the browser SDK's (`optIn`, `optOut`); call its `reset()` on logout.

## Sidekiq

With `sidekiq` (7+) in the Gemfile, `Tasalio.init` adds a client middleware (the enqueuing scope's trace and identity go into the job hash) and a server middleware (a fresh scope per job, a CONSUMER span, the job's class, `jid`, queue and `retry_count` on its errors, each failure captured once). Sidekiq's own `JobRetry::Handled` re-raise is not reported a second time. With `sidekiq_report_after_retries: true` only the last attempt reports. ActiveJob jobs run through Sidekiq are left to the ActiveJob integration. sidekiq-cron 1.12+ and 2.x runs send heartbeats (above).

## Resque

With `resque` in the Gemfile, `Tasalio.init` carries the enqueuing scope's trace and identity in the payload and gives each job a fresh scope, a CONSUMER span and its failure captured once. A Resque worker's child leaves through `exit!`, which runs no exit hook, so the SDK sends what a job queued before `perform` returns. ActiveJob jobs run through Resque are left to the ActiveJob integration, and are sent the same way.

## Sinatra and any Rack app

```ruby
require "tasalio"
Tasalio.init # key from TASALIO_KEY

class App < Sinatra::Base
  use Tasalio::Middleware
end
```

The middleware opens a fresh scope per request (trace from `traceparent`, device and session from `baggage` or the `tsl_did` and `tsl_ses` cookies), sends a SERVER span named by the route, and captures errors that escape the app or that Sinatra turned into a 500.

## Plain Ruby

```ruby
require "tasalio"
Tasalio.init(key: ENV["TASALIO_KEY"])

Tasalio.capture_exception(error, tags: { plan: "pro" })
Tasalio.capture_message("cache cold", "warning")
Tasalio.track("order_placed", { total_cents: 1200 }, user_id: "u_1")
Tasalio.track("order_imported", { total_cents: 900 }, event_id: order.uuid, timestamp: order.placed_at)   # your id makes a retry of your own safe
Tasalio.identify("u_1", { email: "ada@example.com" }, { created: "2026-01-02" })
Tasalio.logger.info("loaded user", user_id: 7)
Tasalio.start_span("load cart") { |span| span.set_attribute("items", 3) }
Tasalio.with_scope { Tasalio.set_user("u_1"); work }   # a forked scope for this block only
Tasalio.flush                                          # true when everything queued was accepted
```

The full surface: `capture_exception`, `capture_message`, `track`, `identify`, `set_traits`, `unset_traits`, `set_user`, `reset`, `set_tag`, `set_tags`, `set_context`, `register`, `unregister`, `add_breadcrumb`, `with_scope`, `enter_scope`, `scope_from_request`, `check_in`, `with_heartbeat` (`monitor`), `start_heartbeat`, `start_span`, `logger`, `flush`, `close`. Every call is guarded: a wrong argument is a logged no-op, never an exception in your code.

**Scope.** Each request and job has its own scope (user, device, session, tags, context, registered properties, breadcrumbs), kept in Fiber storage, so threads and fibers serving other requests never see it. A thread or fiber started inside a request gets its own copy on first use, so its changes stay its own; a pool thread that outlives the request falls back to the process scope. `set_user(nil)` clears the user only. `Tasalio.reset` clears the whole scope: call it in your logout action so the rest of that request is anonymous. The next request starts fresh anyway.

**Processes.** One background thread sends batches every 5 seconds or at 100 records; your code never waits on the network. After a fork (Puma cluster with `preload_app!`, Unicorn, Solid Queue's supervisor, Sidekiq swarm) the child starts its own sender with an empty queue. On exit, `SIGTERM` and `SIGINT` included, the SDK reports an uncaught exception, then flushes within `shutdown_timeout_ms`, errors first; the process then ends as it would have (143 after `SIGTERM`). In a short-lived or serverless process (a Lambda handler, a script) call `Tasalio.flush` before it freezes or `Tasalio.close` before it ends; both return `true` when everything was accepted and never raise.

## Options

Pass them to `Tasalio.init`. An option in code wins over its environment variable.

| Option | Env | Default | |
|---|---|---|---|
| `key` | `TASALIO_KEY` | none | The secret key `tsl_sk_…`. A public `tsl_pk_…` key sends errors and events only. No key: nothing is sent, one error is logged |
| `host` | `TASALIO_HOST` | `https://in.tasalio.com` | |
| `enabled` | `TASALIO_ENABLED` | `true` | |
| `debug` | `TASALIO_DEBUG` | `false` | Logs every drop, hold and response |
| `release` | `TASALIO_RELEASE` | detected | The commit your host or CI sets: `KAMAL_VERSION`, `HEROKU_SLUG_COMMIT`, `RENDER_GIT_COMMIT`, `GITHUB_SHA` (the head commit on pull requests), `CI_COMMIT_SHA`, `CIRCLE_SHA1` and others |
| `environment` | `TASALIO_ENVIRONMENT` | `Rails.env`, else `production` | |
| `service` | `TASALIO_SERVICE` | the Rails app's name | `service.name` on logs and spans |
| `server_name` | | none | `host.name` on logs and spans, `$server_name` on events. The host's name is not sent unless you set it |
| `errors`, `events`, `logs`, `traces` | | `true` | Turn one product off |
| `error_sample_rate`, `event_sample_rate` | | `1` | Events are sampled per person |
| `traces_sample_rate` | `TASALIO_TRACES_SAMPLE_RATE` | `1` | Decided at the root; an incoming `traceparent` is followed |
| `flush_at`, `flush_interval_ms` | | `100`, `5000` | |
| `max_queue_size`, `max_queue_bytes` | | `10000`, `16777216` | At either cap the oldest span goes first, then the oldest log, event and trait update, and an error last. A log or span never pushes out an event or an error |
| `max_batch_size` | | `1000` | Records in one request. Halved after a timeout or a reset, back once a request is accepted |
| `request_timeout_ms`, `shutdown_timeout_ms` | | `10000`, `2000` | |
| `handle_signals` | `TASALIO_HANDLE_SIGNALS` | `true` | The queue is flushed on `SIGTERM` and `SIGINT` before the process ends as it would have. `false`: call `Tasalio.close` yourself |
| `send_default_pii` | | `false` | `true` sends every request header on errors, not only accept, accept-language, content-length, content-type, host, referer and user-agent; values of auth, key, token, cookie and similar headers stay `[Filtered]` |
| `request_headers` | | `[]` | More request header names to send on errors without `send_default_pii` |
| `redacted_keys` | | `[]` | Names or Regexps matched against the key, added to the built-in list (`password`, `token`, `secret`, `auth`, `session`, `cookie`, `card` …) and, in Rails, your `filter_parameters`, matched as Rails matches them (`filter_parameters` are not applied to event properties or traits) |
| `redact_values` | | `[]` | Strings of 8 bytes or more that become `[Filtered]` wherever they appear. The SDK's own key always is |
| `redact_env_values` | | `true` | The values of environment variables whose names are on the key list (`STRIPE_SECRET_KEY`, `DATABASE_PASSWORD`) are filtered the same way; never `PWD` or `OLDPWD` |
| `source_context_lines` | | `5` | Lines of source sent around each of your own frames; `0` sends none |
| `max_errors_per_minute` | | `100` | Of one type and message; the rest are counted, not sent. `0`: no limit |
| `log_level` | `TASALIO_LOG_LEVEL` | `info` | The least severe log line sent: `debug`, `info`, `warn`, `error`, `fatal` or `off` |
| `max_logs_per_second` | `TASALIO_MAX_LOGS_PER_SECOND` | `1000` | Past it, with a burst of ten times as many, the newest lines are counted, not sent. `0`: no limit |
| `ignore_errors` | | `[]` | Strings (substring), regexps or exception classes |
| `before_send`, `before_track`, `before_breadcrumb`, `before_send_log`, `before_send_span` | | none | Return the record, changed or not, or `nil` to drop it |
| `trace_propagation_targets` | | `[]` | Your hosts that receive `traceparent` and `baggage` on outgoing `Net::HTTP` calls |
| `heartbeats` | `TASALIO_HEARTBEATS` | `true`; `false` in development and test | `false` sends no check-in, `true` sends them in development too. A hash names the scheduled jobs that check in (task key or job name to `true`, a handle or a token); `:all` (`all` in the variable) is every scheduled job |
| `sidekiq_report_after_retries` | | `false` | `true` reports a failing Sidekiq job only on its last attempt |
| `integrations` | | `[]` | Objects with `setup(client)` |
| `default_integrations` | | `true` | `false` turns every default below off |
| `disabled_integrations` | | `[]` | Names of defaults to turn off |
| `logger` | | `Rails.logger`, else `$stderr` | Where the SDK writes its own messages |

**What is filtered.** Before a record is queued, and after your `before_*` hook has seen it, the value under a key on the list becomes `[Filtered]`, and so does anything shaped like a secret in any string: a private key, a password in a URL, a secret query parameter or assignment, a JWT, a vendor API key, a `Bearer` or `Basic` value, a card number or IBAN that passes its checksum. Strings are cut to their limits after that, so a secret that straddles a limit does not slip through. This covers errors, source lines, breadcrumbs, logs, spans (SQL literals masked, URLs reduced), event properties, traits and heartbeat output. A value the SDK cannot read as plain data is sent as its class name: the SDK calls none of your objects' methods.

Default integrations: `net_http`, `uncaught` (at exit), `rake` (failed tasks), `warden` (the user), `sidekiq`, `sidekiq_cron`, `resque`, `otel`, and in Rails `rails` (the `Rails.error` subscriber), `active_job`, `action_cable`, `solid_queue`, `rails_logger`, `notifications` (SQL, view and cache spans). `Tasalio::Middleware` is inserted first in the Rails middleware stack.

## OpenTelemetry

If the app already runs the OpenTelemetry SDK (`OpenTelemetry::SDK.configure` in an initializer that loads before Tasalio's), Tasalio adds a span processor to it: each span gets `user.id`, `session.id` and `device.id` and is sent to Tasalio, and errors and logs carry the OpenTelemetry trace. Tasalio's own tracer stands aside.

## Troubleshooting

- `TASALIO_DEBUG=1` (or `debug: true`) logs every drop with its reason, every hold and retry, and every answer from the server. Without it the SDK logs each problem once a minute at most, and never raises into your code.
- `bin/rails tasalio:test` sends an error, an event, a log and a span and prints each answer. Outside Rails: `TASALIO_KEY=tsl_sk_… ruby -rtasalio -e 'Tasalio.init; exit Tasalio.client.self_test'`. Both exit 1 when one was refused or not sent, or when Tasalio is switched off or has no key, and say which. A signal switched off, by you (`logs: false`) or in the project's settings, is printed as off and does not fail them.
- Another gem patches `Net::HTTP` with `alias_method` and the two loop: `disabled_integrations: ["net_http"]`.
- A proxy: `HTTPS_PROXY` and `NO_PROXY` are honoured. A corporate CA: point `SSL_CERT_FILE` at its bundle. The SDK writes nothing to disk, so a read-only filesystem or a missing home directory is fine.

## Overhead

Measured with `ruby bench/overhead.rb` (Ruby 4.0, one arm64 core in Docker), beside the budget every Tasalio SDK holds to:

| | Measured | Budget |
|---|---|---|
| `track` | 3.8 µs, 2.3 KiB allocated | 10 µs, 4 KiB |
| `capture_exception`, the first of its kind | 52 µs | 100 µs |
| `capture_exception`, a repeat | 2.2 µs | 5 µs |
| A request through `Tasalio::Middleware` (scope, server span) | 15 µs p50, 42 µs p99, 6.6 KiB allocated | 20 µs p50, 100 µs p99, 8 KiB |
| Sending, CPU per record | 2.0 µs | 5 µs |
| The queue holding 1,000 records of 1 KiB | 1.1 MiB | 2 MiB |
| Requests per 1,000 events; connections opened by five flushes | 1; 1 | |

CI runs the same script: an allocation, a count or the queue's size over its budget fails the build, and on a pull request so does one more than 10% over the base branch, or a timing over twice it.

Tests inject every failure we know into a local ingest (down, 10 s slow, a response a byte at a time or cut off after its headers, 500, 429, 413, 408, a proxy's HTML page, connection reset, garbage): the app's status codes do not change, the added latency stays under 5 ms a request, heartbeat pings return at once, and `close` returns within its budget.

## Support and stability

- **Ruby** 3.2 to 4.0 (`Fiber[]` storage needs 3.2). A new Ruby is supported on release; one is dropped only in a minor release, six months after it leaves upstream support.
- **Rails** 7.2, 8.0 and 8.1 (the executor's error reporting needs 7.1+). **Sidekiq** 7 and 8, **sidekiq-cron** 1.12+ and 2.x, **Resque** 3.
- CI runs every Ruby against every Rails, the oldest Sidekiq and sidekiq-cron, and Windows.
- **Versioning:** 0.x until 1.0; then the public API (the `Tasalio.*` calls, `Tasalio::Middleware`, `Tasalio::Logger` and the options above) changes only in a major version. Everything else is internal. Deprecations warn once at init and go in the next major.

## For coding agents

```markdown
Tasalio (errors, events, logs, traces, heartbeats) is installed with the `tasalio` gem.
Rails: `bundle add tasalio && bin/rails g tasalio:install`, then set TASALIO_KEY (tsl_sk_...). Nothing else is needed for
errors, logs, traces and the Devise user. Track product events with `Tasalio.track("name", { props })`, link people with
`Tasalio.identify(user.id, { email: user.email })`. Give a Solid Queue recurring task or sidekiq-cron job a heartbeat with
`heartbeats: { "<task key>" => true }` in config/initializers/tasalio.rb; wrap any other scheduled job in
`Tasalio.with_heartbeat("handle", monitor: { schedule: "0 3 * * *" }) { ... }`.
Check the setup with `bin/rails tasalio:test`.
```

## Licence

MIT

<!-- tasalio:footer -->
# Resources

- [Documentation](https://tasalio.com/docs)
- [Connect your coding agent](https://tasalio.com/docs/mcp)
- [The wire format](https://tasalio.com/api.md)
- [How every Tasalio SDK behaves](https://github.com/tasalio/spec)
- [Changelog](https://github.com/tasalio/ruby/blob/main/CHANGELOG.md)
- [Bug tracker](https://github.com/tasalio/ruby/issues)
<!-- /tasalio:footer -->
