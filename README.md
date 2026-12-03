<!-- tasalio:header -->
<p align="center">
  <a href="https://tasalio.com" target="_blank">
    <picture>
      <source srcset=".github/readme/logo-white.svg" media="(prefers-color-scheme: dark)" />
      <img src=".github/readme/logo.svg" alt="Tasalio" width="260" />
    </picture>
  </a>
</p>
<p align="center">Your whole product, run from your coding agent.</p>
<p align="center">
  <a href="https://github.com/tasalio/ruby/actions/workflows/ci.yml"><img src="https://github.com/tasalio/ruby/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-0E9F5B" alt="MIT licence" /></a>
</p>

# What's Tasalio?

Tasalio is error tracking, session replay, logs, traces, product and web analytics, and uptime checks in one place, built for your coding agent to read and act on. Claude Code, Cursor or Codex connects to the [Tasalio MCP server](https://tasalio.com/docs/mcp), reads the errors, sessions, logs, traces and events of the same users, and writes the fix. After the release, Tasalio checks whether the error came back. Hosted in Helsinki, Finland.

<p align="center">
  <img src=".github/readme/errors.png" width="270" alt="An error with the line that broke" />
  <img src=".github/readme/logs.png" width="270" alt="Logs" />
  <img src=".github/readme/traces.png" width="270" alt="Traces" />
  <img src=".github/readme/web-analytics.png" width="270" alt="Web analytics" />
  <img src=".github/readme/overview.png" width="270" alt="A project at a glance" />
</p>

## Official Tasalio SDKs

<p align="center">
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/javascript.svg" height="40" alt="JavaScript" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/next-js.svg" height="40" alt="Next.js" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/node-js.svg" height="40" alt="Node.js" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/tanstack-start.svg" height="40" alt="TanStack Start" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/react-native.svg" height="40" alt="React Native" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/nuxt.svg" height="40" alt="Nuxt" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/sveltekit.svg" height="40" alt="SvelteKit" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/astro.svg" height="40" alt="Astro" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/angular.svg" height="40" alt="Angular" /></a>
  <a href="https://github.com/tasalio/js"><img src=".github/readme/sdk-pills/react-router.svg" height="40" alt="React Router" /></a>
  <a href="https://github.com/tasalio/php"><img src=".github/readme/sdk-pills/php.svg" height="40" alt="PHP" /></a>
  <a href="https://github.com/tasalio/php"><img src=".github/readme/sdk-pills/laravel.svg" height="40" alt="Laravel" /></a>
  <a href="https://github.com/tasalio/php"><img src=".github/readme/sdk-pills/symfony.svg" height="40" alt="Symfony" /></a>
  <a href="https://github.com/tasalio/python"><img src=".github/readme/sdk-pills/python.svg" height="40" alt="Python" /></a>
  <a href="https://github.com/tasalio/python"><img src=".github/readme/sdk-pills/django.svg" height="40" alt="Django" /></a>
  <a href="https://github.com/tasalio/python"><img src=".github/readme/sdk-pills/fastapi.svg" height="40" alt="FastAPI" /></a>
  <a href="https://github.com/tasalio/ruby"><img src=".github/readme/sdk-pills/ruby.svg" height="40" alt="Ruby" /></a>
  <a href="https://github.com/tasalio/ruby"><img src=".github/readme/sdk-pills/rails.svg" height="40" alt="Rails" /></a>
  <a href="https://github.com/tasalio/go"><img src=".github/readme/sdk-pills/go.svg" height="40" alt="Go" /></a>
  <a href="https://github.com/tasalio/rust"><img src=".github/readme/sdk-pills/rust.svg" height="40" alt="Rust" /></a>
  <a href="https://github.com/tasalio/flutter"><img src=".github/readme/sdk-pills/flutter.svg" height="40" alt="Flutter" /></a>
  <a href="https://github.com/tasalio/cli"><img src=".github/readme/sdk-pills/cli.svg" height="40" alt="CLI" /></a>
  <a href="https://github.com/tasalio/agent"><img src=".github/readme/sdk-pills/coding-agents.svg" height="40" alt="Coding agents" /></a>
</p>

# Official Tasalio SDK for Ruby and Rails
<!-- /tasalio:header -->

Errors, events, logs, traces and heartbeats from Ruby and Rails to [Tasalio](https://tasalio.com). Ruby 3.2+, Rails 7.2 to 8.1, Sidekiq 7+. Nothing to install beyond Ruby's own `logger` gem.

## Rails

```bash
bundle add tasalio
bin/rails g tasalio:install
```

Set the project's secret key (`tsl_sk_…`) in `TASALIO_KEY`, or under `tasalio: key:` in `bin/rails credentials:edit`. That is all: with the key alone the Railtie sends

- **errors** through `Rails.error` (requests, ActiveJob, Solid Queue, GoodJob, `rails runner`), ActionCable channels and failed rake tasks, once each, with the route, controller, action, user and anything you set with `Rails.error.set_context`. What Rails answers with a 4xx (`rescue_responses`) is not reported, nor an error caused by one. Your `filter_parameters` are filtered from errors, logs and spans.
- **the user** from Warden and Devise on every error, event, log and span, as soon as the request loads it (`authenticate_user!`, `current_user`); Tasalio never queries for it. For anything else, `Tasalio.set_user(current_user)` or `Tasalio.identify(user.id, email: user.email)`.
- **logs**: `Rails.logger` broadcasts to Tasalio as OTLP (info and above), with the request's trace, user and request id. `Rails.logger.error(exception)` is also an error.
- **traces**: a span per request, per job, per `Net::HTTP` call, and per `sql.active_record` query (literals masked), view render and cache call.
- **jobs**: ActiveJob carries the request's trace and identity in its own serialisation; each job runs in its own scope with its class, id, queue and attempt on errors and its span; a failure that escapes the job (after `retry_on`) is captured once; the sender is woken after each job.
- **heartbeats** for Solid Queue recurring tasks and sidekiq-cron jobs you map to a token (below).

`rails tasalio:test` sends an error, an event, a log and a span and prints what the server answered.

### Heartbeats

Map a Solid Queue recurring task key (`config/recurring.yml`) or a sidekiq-cron job name to the heartbeat's token:

```ruby
Tasalio.init(heartbeats: { "nightly_cleanup" => ENV["TASALIO_HEARTBEAT_NIGHTLY"] })
```

Each run sends `start`, then `ok` (also when the block leaves with `break`, `return` or `throw`), or `fail` with the error. Pings are queued for the background thread, in order, so a job never waits on Tasalio, even when it is down. Anything else (GoodJob cron, rake, a script):

```ruby
Tasalio.monitor("<token>") { NightlySync.run }      # start, then ok or fail; returns the block's value
Tasalio.check_in("<token>", 3)                        # an exit code; "start", "ok", "fail" also work
```

### Hotwire, Turbo and importmap

Page views, web vitals and replay come from the browser SDK, not this gem. Turbo Drive navigates with `history.pushState`, which the browser SDK follows, so each Turbo visit is a page view with no Turbo-specific code. An importmap app loads it with a script tag in `app/views/layouts/application.html.erb`, served from Tasalio's own host:

```erb
<script src="https://in.tasalio.com/sdk/<version>/tasalio.min.js" data-key="tsl_pk_…" integrity="sha384-…" crossorigin="anonymous" async></script>
```

Use the public key there (`tsl_pk_…`), never the secret one. The browser SDK writes the `tsl_did` and `tsl_ses` cookies and sends `baggage` on its own requests, so a server error, log or event belongs to the same visitor and session with no code here. Consent is the browser SDK's (`optIn`, `optOut`); call its `reset()` on logout.

## Sidekiq

With `sidekiq` (7+) in the Gemfile, `Tasalio.init` adds a client middleware (the enqueuing scope's trace and identity go into the job hash) and a server middleware (a fresh scope per job, a CONSUMER span, the job's class, `jid`, queue and `retry_count` on its errors, each failure captured once). Sidekiq's own `JobRetry::Handled` re-raise is not reported a second time. With `sidekiq_report_after_retries: true` only the last attempt reports. ActiveJob jobs run through Sidekiq are left to the ActiveJob integration. sidekiq-cron 1.12+ and 2.x runs send heartbeats (above).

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
Tasalio.identify("u_1", { email: "ada@example.com" }, { created: "2026-01-02" })
Tasalio.logger.info("loaded user", user_id: 7)
Tasalio.start_span("load cart") { |span| span.set_attribute("items", 3) }
Tasalio.with_scope { Tasalio.set_user("u_1"); work }   # a forked scope for this block only
Tasalio.flush                                          # true when everything queued was accepted
```

The full surface: `capture_exception`, `capture_message`, `track`, `identify`, `set_traits`, `unset_traits`, `set_user`, `reset`, `set_tag`, `set_tags`, `set_context`, `register`, `unregister`, `add_breadcrumb`, `with_scope`, `enter_scope`, `scope_from_request`, `check_in`, `with_heartbeat` (`monitor`), `start_span`, `logger`, `flush`, `close`. Every call is guarded: a wrong argument is a logged no-op, never an exception in your code.

**Scope.** Each request and job has its own scope (user, device, session, tags, context, registered properties, breadcrumbs), kept in Fiber storage, so threads and fibers serving other requests never see it. A thread or fiber started inside a request gets its own copy on first use, so its changes stay its own; a pool thread that outlives the request falls back to the process scope. `set_user(nil)` clears the user only. `Tasalio.reset` clears the whole scope: call it in your logout action so the rest of that request is anonymous. The next request starts fresh anyway.

**Processes.** One background thread sends batches every 5 seconds or at 100 records; your code never waits on the network. After a fork (Puma cluster with `preload_app!`, Unicorn, Solid Queue's supervisor, Sidekiq swarm) the child starts its own sender with an empty queue. On exit the SDK reports an uncaught exception, then flushes within `shutdown_timeout_ms`. In a short-lived or serverless process (a Lambda handler, a script) call `Tasalio.flush` before it freezes or `Tasalio.close` before it ends; both return `true` when everything was accepted and never raise.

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
| `errors`, `events`, `logs`, `traces` | | `true` | Turn one product off |
| `error_sample_rate`, `event_sample_rate` | | `1` | Events are sampled per person |
| `traces_sample_rate` | `TASALIO_TRACES_SAMPLE_RATE` | `1` | Decided at the root; an incoming `traceparent` is followed |
| `flush_at`, `flush_interval_ms` | | `100`, `5000` | |
| `max_queue_size` | | `1000` | Events go before errors |
| `request_timeout_ms`, `shutdown_timeout_ms` | | `10000`, `2000` | |
| `send_default_pii` | | `false` | `true` keeps `Authorization` and `Cookie` headers on errors |
| `redacted_keys` | | `[]` | Added to the built-in list (`password`, `token`, `secret`, `auth`, `session`, `cookie`, `card` …) and, in Rails, your `filter_parameters` (not applied to event properties) |
| `ignore_errors` | | `[]` | Strings (substring), regexps or exception classes |
| `before_send`, `before_track`, `before_breadcrumb`, `before_send_log`, `before_send_span` | | none | Return the record, changed or not, or `nil` to drop it |
| `trace_propagation_targets` | | `[]` | Your hosts that receive `traceparent` and `baggage` on outgoing `Net::HTTP` calls |
| `heartbeats` | | `{}` | Solid Queue task keys or sidekiq-cron names to heartbeat tokens |
| `sidekiq_report_after_retries` | | `false` | `true` reports a failing Sidekiq job only on its last attempt |
| `integrations` | | `[]` | Objects with `setup(client)` |
| `default_integrations` | | `true` | `false` turns every default below off |
| `disabled_integrations` | | `[]` | Names of defaults to turn off |
| `logger` | | `Rails.logger`, else `$stderr` | Where the SDK writes its own messages |

Default integrations: `net_http`, `uncaught` (at exit), `rake` (failed tasks), `warden` (the user), `sidekiq`, `sidekiq_cron`, `otel`, and in Rails `rails` (the `Rails.error` subscriber), `active_job`, `action_cable`, `solid_queue`, `rails_logger`, `notifications` (SQL, view and cache spans). `Tasalio::Middleware` is inserted first in the Rails middleware stack.

## OpenTelemetry

If the app already runs the OpenTelemetry SDK (`OpenTelemetry::SDK.configure` in an initializer that loads before Tasalio's), Tasalio adds a span processor to it: each span gets `user.id`, `session.id` and `device.id` and is sent to Tasalio, and errors and logs carry the OpenTelemetry trace. Tasalio's own tracer stands aside.

## Troubleshooting

- `TASALIO_DEBUG=1` (or `debug: true`) logs every drop with its reason, every hold and retry, and every answer from the server. Without it the SDK logs each problem once a minute at most, and never raises into your code.
- `bin/rails tasalio:test` sends an error, an event, a log and a span and prints each answer. Outside Rails: `TASALIO_KEY=tsl_sk_… ruby -rtasalio -e 'Tasalio.init; exit Tasalio.client.self_test'`.
- Another gem patches `Net::HTTP` with `alias_method` and the two loop: `disabled_integrations: ["net_http"]`.
- A proxy: `HTTPS_PROXY` and `NO_PROXY` are honoured. A corporate CA: point `SSL_CERT_FILE` at its bundle. The SDK writes nothing to disk, so a read-only filesystem or a missing home directory is fine.

## Overhead

Measured with `ruby -Ilib bench/overhead.rb` (Ruby 3.4, one arm64 core in Docker; CI prints the same on Ruby 4.0):

| | |
|---|---|
| A request through `Tasalio::Middleware` (scope, server span) | 11 µs added |
| The same request with one `track` and one log line | 28 µs added |
| A log line while the ingest is down and the queue is full | 4 µs |
| Memory held by a full queue (1,000 each of 1 KB logs, events and spans) | 3.7 MB; capped at 16 MB of records in any case |
| CPU from `track` to a gzipped POST, per 1,000 events | 13 ms: serialising on the calling thread, gzip and the POST on the background thread |

Tests inject every failure we know into a local ingest (down, 10 s slow, 500, 429, 413, connection reset, garbage): the app's status codes do not change, the added latency stays under 5 ms a request, heartbeat pings return at once, and `close` returns within its budget.

## Support and stability

- **Ruby** 3.2 to 4.0 (`Fiber[]` storage needs 3.2). A new Ruby is supported on release; one is dropped only in a minor release, six months after it leaves upstream support.
- **Rails** 7.2, 8.0 and 8.1 (the executor's error reporting needs 7.1+). **Sidekiq** 7 and 8, **sidekiq-cron** 1.12+ and 2.x.
- CI runs every Ruby against every Rails, the oldest Sidekiq and sidekiq-cron, and Windows.
- **Versioning:** 0.x until 1.0; then the public API (the `Tasalio.*` calls, `Tasalio::Middleware`, `Tasalio::Logger` and the options above) changes only in a major version. Everything else is internal. Deprecations warn once at init and go in the next major.

## For coding agents

```markdown
Tasalio (errors, events, logs, traces, heartbeats) is installed with the `tasalio` gem.
Rails: `bundle add tasalio && bin/rails g tasalio:install`, then set TASALIO_KEY (tsl_sk_...). Nothing else is needed for
errors, logs, traces and the Devise user. Track product events with `Tasalio.track("name", { props })`, link people with
`Tasalio.identify(user.id, { email: user.email })`, heartbeats with `heartbeats: { "<recurring task key>" => token }` in
config/initializers/tasalio.rb. Check the setup with `bin/rails tasalio:test`.
```

## Licence

MIT

<!-- tasalio:footer -->
# Resources

- [Documentation](https://tasalio.com/docs)
- [Connect your coding agent](https://tasalio.com/docs/mcp)
- [The wire format](https://tasalio.com/api.md)
- [How every Tasalio SDK behaves](https://github.com/tasalio/spec)
- [Changelog](CHANGELOG.md)
- [Bug tracker](https://github.com/tasalio/ruby/issues)
<!-- /tasalio:footer -->
