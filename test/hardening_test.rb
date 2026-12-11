# frozen_string_literal: true

require_relative "helper"
require "open3"
require "rbconfig"
require "rake"
require "sidekiq"
require "sidekiq-cron"

# Scope inheritance, sampling, heartbeats that leave early, hostile input, Rake and Sidekiq options.
class HardeningTest < Minitest::Test
  class Recorder
    attr_reader :requests

    def initialize = @requests = []

    def call(_method, url, _headers, body, _timeout)
      body = Zlib.gunzip(body) if body&.b&.start_with?("\x1f\x8b".b)
      @requests << [URI(url).path, body && body.start_with?("{") ? JSON.parse(body) : body]
      [URI(url).path.start_with?("/v1/batch", "/v1/errors") ? 202 : 200, {}, "{}"]
    end

    def errors = @requests.select { |p, _| p == "/v1/errors" }.flat_map { |_, b| b["errors"] }
    def spans = @requests.select { |p, _| p == "/v1/traces" }.flat_map { |_, b| b["resourceSpans"][0]["scopeSpans"][0]["spans"] }
    def check_ins = @requests.select { |p, _| p == "/v1/check-ins" }.map { |_, b| b.values_at("handle", "status", "exitCode").compact }
    def pings = @requests.map(&:first).select { |p| p.start_with?("/v1/check-ins/") }
  end

  RECORDER = Recorder.new
  Tasalio.init(key: "tsl_sk_test", host: "https://ingest.test", transport: RECORDER, flush_interval_ms: 60_000,
               heartbeats: :all, disabled_integrations: ["uncaught"])
  MAIN = Tasalio.client

  def setup = RECORDER.requests.clear

  def client(**opts)
    rec = Recorder.new
    [Tasalio::Client.new({ key: "tsl_sk_test", host: "https://ingest.test", transport: rec, flush_interval_ms: 60_000 }.merge(opts)), rec]
  end

  def test_a_child_thread_gets_its_own_copy_of_the_scope
    Tasalio.with_scope do
      Tasalio.set_user("parent")
      assert_equal "parent", Thread.new { Tasalio.client.scope.user_id }.value
      assert_equal "child", Thread.new { Tasalio.set_user("child"); Tasalio.client.scope.user_id }.value
      assert_equal "parent", Tasalio.client.scope.user_id
    end
  end

  def test_a_pool_thread_started_in_a_request_does_not_keep_it
    go = Queue.new
    worker = nil
    Tasalio::Middleware.new(lambda do |_|
      Tasalio.set_user("req-user")
      worker = Thread.new { go.pop && Tasalio.client.scope.user_id }
      [200, {}, ["ok"]]
    end).call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/")
    go << 1
    assert_nil worker.value
  end

  def test_jobs_without_metadata_each_start_their_own_trace
    c, rec = client(traces_sample_rate: 0.3)
    40.times { c.job("CleanupJob", "sidekiq", "default", nil) { nil } }
    assert c.flush
    jobs = rec.spans.select { |s| s["kind"] == 5 }
    assert_operator jobs.size, :>, 0
    assert_operator jobs.size, :<, 40
  end

  def test_with_heartbeat_sends_ok_on_break_and_throw
    [1].each { Tasalio.with_heartbeat("on-break") { break } }
    catch(:done) { Tasalio.with_heartbeat("on-throw") { throw :done } }
    assert Tasalio.flush
    assert_equal [%w[on-break start], %w[on-break ok], %w[on-throw start], %w[on-throw ok]], RECORDER.check_ins
  end

  def test_hostile_span_values_cost_only_themselves
    Tasalio.start_span("caf\xFF".b) do |span|
      span.set_attribute("ratio", Float::NAN)
      span.set_attribute("raw", "\xFF\xFE".b)
      span.set_attribute("obj", Object.new.tap { |o| o.define_singleton_method(:to_s) { raise "no" } })
    end
    Tasalio::Middleware.new(->(_) { [200, {}, ["ok"]] }).call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/caf\xFF".b)
    assert Tasalio.flush
    names = RECORDER.spans.map { |s| s["name"] }
    assert_includes names, "caf�"
    assert_includes names, "GET"
    span = RECORDER.spans.find { |s| s["name"] == "caf�" }
    assert_equal [["raw", "\uFFFD\uFFFD"], ["obj", "[Object]"]], span["attributes"].map { |a| [a["key"], a.dig("value", "stringValue")] }
  end

  def test_traits_tags_and_span_attributes_go_through_key_redaction
    c, rec = client(redacted_keys: ["pin"])
    c.identify("u-1", { "plan" => "pro", "api_token" => "t1", "pin" => "1234" }, { "first_secret" => "s1" })
    c.set_tag("auth_token", "t2")
    c.set_tag("pin", "1234")
    c.capture_message("tagged", tags: { "session_key" => "t3", "region" => "eu" })
    c.with_scope do |scope|
      scope.session_id = "s-1"
      c.start_span("work", attributes: { "api_key" => "k1", "db" => { "password" => "p" } }) do |span|
        span.set_attribute("pin", "1234")
        span.set_attribute("rows", 3)
      end
    end
    assert c.flush
    identify = rec.requests.find { |p, _| p == "/v1/batch" }[1]["identify"][0]
    assert_equal({ "plan" => "pro", "api_token" => "[Filtered]", "pin" => "[Filtered]" }, identify["$set"])
    assert_equal({ "first_secret" => "[Filtered]" }, identify["$set_once"])
    assert_equal({ "auth_token" => "[Filtered]", "pin" => "[Filtered]", "session_key" => "[Filtered]", "region" => "eu" }, rec.errors.first["tags"])
    attrs = rec.spans.first["attributes"].to_h { |a| [a["key"], a["value"].values.first] }
    assert_equal({ "api_key" => "[Filtered]", "db" => '{"password":"[Filtered]"}', "pin" => "[Filtered]", "rows" => "3",
                   "user.id" => "u-1", "session.id" => "s-1" }, attrs)
  end

  def test_redacted_keys_take_patterns
    c, rec = client(redacted_keys: [/\Aroute_no\z/i])
    c.capture_message("pattern", context: { "Route_No" => "021000021", "route_name" => "home" })
    assert c.flush
    assert_equal ["[Filtered]", "home"], rec.errors.first["context"].values_at("Route_No", "route_name")
  end

  def test_exit_codes_outside_0_to_255_and_signal_kills_are_failures
    c, rec = client
    scripts = ["exit 0", "exit 3"]
    scripts << "Process.kill(:KILL, Process.pid)" unless Gem.win_platform? # a killed Windows process has an exit code
    statuses = [0, 3, 255, -1, 256, 1.5, Float::NAN] + scripts.map { |code| Process.wait2(spawn(RbConfig.ruby, "-e", code))[1] }
    statuses.each { |s| assert c.check_in("t", s), s.inspect }
    assert c.flush
    expected = [%w[ok], ["fail", 3], ["fail", 255], %w[fail], %w[fail], %w[fail], %w[fail], %w[ok], ["fail", 3], %w[fail]].first(statuses.size)
    assert_equal expected.map { |e| ["t", *e] }, rec.check_ins
  end

  TOKEN = "0123456789abcdef0123456789abcdef"

  def test_a_token_is_pinged_on_its_own_route_with_the_exit_code
    c, rec = client
    [:start, 0, 3, 256].each { |s| assert c.check_in(TOKEN, s, run_id: "r-1", output: "tail") }
    assert c.flush
    assert_equal ["/start", "", "/3", "/fail"].map { |s| "/v1/check-ins/#{TOKEN}#{s}" }, rec.pings
    assert_empty rec.check_ins
  end

  def test_a_redirected_check_in_is_final_whatever_its_body
    sent = 0
    transport = lambda do |_m, url, *|
      next [200, {}, "{}"] unless url.include?("/v1/check-ins")

      sent += 1
      [302, { "Content-Type" => "text/html", "Location" => "https://login.example" }, "<html>sign in</html>"]
    end
    clock = Struct.new(:now) { def sleep(seconds) = self.now += seconds }.new(0.0)
    c, = client(transport: transport, heartbeats: true, clock: clock)
    c.check_in("nightly", :start)
    refute c.flush(5_000)
    assert_equal 1, sent
  end

  # A heartbeat counts against the plan, so a scheduled job checks in only when the app names it: with a handle,
  # true for its own name, or a token as in 0.2. heartbeats: :all names every one.
  def test_only_the_scheduled_jobs_the_app_names_check_in
    log = StringIO.new
    c, rec = client(heartbeats: { "nightly" => TOKEN, "Weekly Report" => true, weekly_digest: "digest" }, logger: ::Logger.new(log))
    assert_equal [TOKEN, "weekly-report", "digest", nil],
                 ["nightly", "Weekly Report", "weekly_digest", "hourly"].map { |name| c.scheduled_heartbeat(name) }
    assert_equal 1, c.job("NightlyJob", "sidekiq", "default", { "heartbeat" => "nightly" }) { 1 }
    assert_equal 2, c.job("HourlyJob", "sidekiq", "default", { "heartbeat" => "hourly" }) { 2 }
    assert_equal 3, c.job("ReportJob", "sidekiq", "default", { "heartbeat" => "Weekly Report", "monitor" => { "schedule" => "0 9 * * 1" } }) { 3 }
    assert c.flush
    assert_equal ["/v1/check-ins/#{TOKEN}/start", "/v1/check-ins/#{TOKEN}"], rec.pings.map { |p| p.split("?").first }
    assert_equal [%w[weekly-report start], %w[weekly-report ok]], rec.check_ins
    assert_empty log.string, "the hash is not deprecated"

    assert_nil client.first.scheduled_heartbeat("hourly"), "no job checks in unless it is named"
    assert_nil client(heartbeats: true).first.scheduled_heartbeat("hourly")
    assert_equal "hourly-sync", client(heartbeats: :all).first.scheduled_heartbeat("Hourly Sync")
    assert_nil client(heartbeats: :all, environment: "development").first.scheduled_heartbeat("Hourly Sync")
    assert_nil client(heartbeats: { "nightly" => true }, environment: "test").first.scheduled_heartbeat("nightly")
  end

  def test_the_hundred_and_first_waiting_ping_is_dropped_and_the_newest_at_that
    c, = client(transport: ->(*) { sleep 0.2; [503, {}, ""] }, logger: ::Logger.new(nil))
    results = 105.times.map { |i| c.check_in("job-#{i}", :ok) }
    assert_operator results.count(true), :<=, 101, "one may already be with the sender"
    assert results.first(100).all?
    refute results.last
    c.close(50)
  end

  def test_a_rack_request_sends_seven_headers_a_reduced_path_and_a_reduced_outgoing_url
    env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/users/48213/orders", "QUERY_STRING" => "token=t", "rack.url_scheme" => "https",
            "HTTP_HOST" => "app.test", "HTTP_USER_AGENT" => "ua", "CONTENT_TYPE" => "text/plain", "HTTP_X_API_KEY" => "k1",
            "HTTP_CF_CONNECTING_IP" => "203.0.113.7", "HTTP_STRIPE_SIGNATURE" => "s" }
    [[false, { "host" => "app.test", "user-agent" => "ua", "content-type" => "text/plain" }],
     [true, { "host" => "app.test", "user-agent" => "ua", "content-type" => "text/plain", "x-api-key" => "[Filtered]",
              "cf-connecting-ip" => "203.0.113.7", "stripe-signature" => "[Filtered]" }]].each do |pii, headers|
      c, rec = client(send_default_pii: pii)
      app = lambda do |_|
        c.outgoing(Net::HTTP::Get.new("/bot123456:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw/send?chat_id=1"), Net::HTTP.new("api.test", 8443)) { Net::HTTPOK.new("1.1", "200", "OK") }
        raise "rack boom"
      end
      assert_raises(RuntimeError) { Tasalio::Middleware.new(app, c).call(env.dup) }
      assert c.flush
      assert_equal ["https://app.test/users/*/orders", headers], rec.errors.first["request"].values_at("url", "headers")
      attr = ->(kind, key) { rec.spans.find { |s| s["kind"] == kind }["attributes"].find { |a| a["key"] == key }.dig("value", "stringValue") }
      assert_equal ["/users/*/orders", "http://api.test:8443/*/send"], [attr.(2, "url.path"), attr.(3, "url.full")]
    end
  end

  def test_one_record_that_is_not_json_does_not_drop_the_batch
    c, rec = client(before_send_log: ->(r) { r["bad"] = Float::NAN if r.dig("body", "stringValue") == "poison"; r })
    c.logger.info("fine 1")
    c.logger.info("poison")
    c.logger.info("fine 2")
    c.flush
    bodies = rec.requests.select { |p, _| p == "/v1/logs" }.flat_map { |_, b| b["resourceLogs"][0]["scopeLogs"][0]["logRecords"] }.map { |l| l.dig("body", "stringValue") }
    assert_equal ["fine 1", "fine 2"], bodies
  end

  def test_odd_exceptions_and_strings
    bad = Class.new(StandardError) { def message = raise("no message for you") }
    refute_empty Tasalio.capture_exception(bad.new)
    assert_equal "café", Tasalio::Normalize.text("caf\xE9".dup.force_encoding("Windows-1252"), 100)
    frame = Tasalio::Errors.frame("config.ru:3:in `block in <main>'", "/srv/app", {}, 5)
    assert frame["in_app"], "a relative path is the app's own"
    refute Tasalio::Errors.frame("<internal:kernel>:90:in `tap'", "/srv/app", {}, 5)["in_app"]
  end

  def test_a_before_send_that_reports_again_does_not_recurse
    c, rec = client(before_send: ->(e) { Tasalio.capture_message("again"); e })
    Tasalio.instance_variable_set(:@client, c)
    refute_empty c.capture_message("first")
    assert c.flush
    assert_equal ["first"], rec.errors.map { |e| e.dig("exceptions", 0, "value") }
  ensure
    Tasalio.instance_variable_set(:@client, MAIN)
  end

  def test_ignore_errors_and_noise_look_at_causes
    c, rec = client(ignore_errors: [KeyError])
    begin
      begin
        raise KeyError, "inner"
      rescue KeyError
        raise "outer"
      end
    rescue RuntimeError => e
      c.capture_exception(e)
    end
    assert c.flush
    assert_empty rec.errors
  end

  def test_a_failed_rake_task_is_reported
    app = Rake::Application.new
    app.instance_variable_set(:@top_level_tasks, ["db:broken"])
    capture_io { app.display_error_message(RuntimeError.new("rake broke")) }
    assert Tasalio.flush
    e = RECORDER.errors.find { |x| x.dig("exceptions", 0, "value") == "rake broke" }
    assert_equal ["uncaught", "db:broken"], [e.dig("mechanism", "type"), e.dig("tags", "rake.task")]
  end

  def test_sidekiq_job_context_and_report_after_retries
    worker = Tasalio::Sidekiq::ServerMiddleware.new
    Tasalio.client.options[:sidekiq_report_after_retries] = true
    first = { "class" => "SyncWorker", "jid" => "j9", "retry" => 3 }
    last = first.merge("retry_count" => 2)
    assert_raises(RuntimeError) { worker.call(nil, first, "low") { raise "sync broke 1" } }
    assert_raises(RuntimeError) { worker.call(nil, last, "low") { raise "sync broke 2" } }
    assert Tasalio.flush
    sync = RECORDER.errors.select { |e| e.dig("exceptions", 0, "value").start_with?("sync broke") }
    assert_equal ["sync broke 2"], sync.map { |e| e.dig("exceptions", 0, "value") }
    assert_equal({ "class" => "SyncWorker", "id" => "j9", "queue" => "low", "retry_count" => 2 }, sync[0].dig("context", "job"))
  ensure
    Tasalio.client.options[:sidekiq_report_after_retries] = false
  end

  def test_sidekiq_cron_hooks_enque_and_keeps_keywords
    klass = Class.new do
      def name = "Nightly sync"
      def cron = "0 3 * * * Europe/Amsterdam"
      def enque!(time = nil, at: nil) = [time, at, Fiber[:tasalio_heartbeat]]
    end
    klass.prepend(Tasalio::Sidekiq::CronJob)
    monitor = { "name" => "Nightly sync", "schedule" => "0 3 * * *", "timezone" => "Europe/Amsterdam" }
    assert_equal [1, 5, ["Nightly sync", monitor]], klass.new.enque!(1, at: 5)
  end

  def test_the_readme_self_test_line_exits_1_and_says_why_when_nothing_is_sent
    { "the key is missing, set TASALIO_KEY" => { "TASALIO_KEY" => nil },
      "Tasalio is switched off (enabled is false)" => { "TASALIO_KEY" => "tsl_sk_test", "TASALIO_ENABLED" => "false" } }.each do |why, env|
      out, err, status = Open3.capture3(env, RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-rtasalio",
                                        "-e", "Tasalio.init; exit Tasalio.client.self_test")
      assert_equal "nothing was sent: #{why}\n", out
      assert_equal 1, status.exitstatus
      refute_includes err, "Error"
    end
  end

  def test_the_self_test_answers_for_each_signal_that_is_on
    c, = client(logs: false, error_sample_rate: 0, event_sample_rate: 0, traces_sample_rate: 0)
    assert c.self_test(out = StringIO.new)
    assert_equal ["error    /v1/errors  202 {}", "event    /v1/batch   202 {}", "log      off: the logs option is false",
                  "span     /v1/traces  200 {}", "all accepted"], out.string.lines(chomp: true)

    c, = client(key: "tsl_pk_test", traces: false, logger: Logger.new(IO::NULL))
    refute c.self_test(out = StringIO.new)
    assert_equal ["error    /v1/errors  202 {}", "event    /v1/batch   202 {}",
                  "log      not sent: logs and spans need the secret key (tsl_sk_…)", "span     off: the traces option is false",
                  "not everything was accepted; see the lines above"], out.string.lines(chomp: true)

    refusing = ->(_method, url, *) { [url.end_with?("/v1/logs") ? 400 : 200, {}, "{}"] }
    c, = client(transport: refusing, logger: Logger.new(IO::NULL))
    refute c.self_test(out = StringIO.new)
    assert_equal ["log      /v1/logs    400 {}", "span     /v1/traces  200 {}", "not everything was accepted; see the lines above"],
                 out.string.lines(chomp: true)[2..]

    project = ->(_method, url, *) { [200, {}, url.end_with?("/v1/config") ? '{"services":{"traces":false}}' : "{}"] }
    c, = client(transport: project)
    assert c.self_test(out = StringIO.new)
    assert_equal ["span     off: switched off in the project's settings", "all accepted"], out.string.lines(chomp: true)[3..]
  end

  def test_release_detection_follows_the_spec_order
    keep = ENV.to_h
    (Tasalio::Client::RELEASE_ENV + ["FLY_IMAGE_REF"]).each { |n| ENV.delete(n) }
    ENV["FLY_IMAGE_REF"] = "registry.fly.io/app:deployment-1"
    assert_nil client.first.options[:release]
    ENV["HEROKU_BUILD_COMMIT"] = "HEROKU_BUILD_COMMIT"
    ENV["CIRCLE_SHA1"] = "abc123"
    assert_equal "abc123", client.first.options[:release]
  ensure
    ENV.replace(keep)
  end

  def test_concurrent_captures_flushes_and_close
    c, rec = client
    threads = 8.times.map do |t|
      Thread.new do
        50.times do |i|
          c.track("t#{t}", { i: i })
          c.flush(0)
        end
      end
    end
    threads.each(&:join)
    closers = 3.times.map { Thread.new { c.close } }
    assert_equal [true], closers.map(&:value).uniq
    assert_equal 400, rec.requests.select { |p, _| p == "/v1/batch" }.sum { |_, b| b["batch"].size }
  end

  def items(rec, path, key) = rec.requests.select { |p, _| p == path }.flat_map { |_, b| b[key] }
  def logs(rec) = rec.requests.select { |p, _| p == "/v1/logs" }.flat_map { |_, b| b["resourceLogs"][0]["scopeLogs"][0]["logRecords"] }
  def attrs(record) = record["attributes"].to_h { |a| [a["key"], a["value"].values.first] }

  # Section 16.1: at the byte cap the oldest span goes first, then the oldest log, then the oldest event; an error last.
  def test_max_queue_bytes_evicts_spans_then_logs_then_events_and_an_error_last
    c, rec = client(max_queue_bytes: 26_000, flush_at: 10_000, source_context_lines: 0)
    big = (0...20).to_h { |i| ["p#{i}", "e" * 250] }
    c.with_scope(c.root.fresh) { c.start_span("work", attributes: { "note" => "s" * 2000 }) { nil } }
    c.logger.info("l" * 5000)
    c.track("first", big)
    c.capture_message("kept " + ("m" * 300))
    4.times { |i| c.track("more#{i}", big) }
    assert c.flush
    assert_equal ["kept #{"m" * 300}"], items(rec, "/v1/errors", "errors").map { |e| e.dig("exceptions", 0, "value") }
    assert_empty rec.spans
    assert_empty logs(rec)
    assert_equal %w[more0 more1 more2 more3], items(rec, "/v1/batch", "batch").map { |e| e["name"] }
    report = rec.requests.filter_map { |_, b| Hash === b && b.dig("client_report", "discarded") }.flatten
    assert_equal %w[event log span], report.select { |r| r["reason"] == "queue_overflow" }.map { |r| r["category"] }.sort
  end

  def test_a_log_that_finds_no_log_or_span_to_evict_is_itself_dropped
    # The release is set so the cap measures the same records wherever this runs: CI's GITHUB_SHA would add 40 bytes to each.
    c, rec = client(max_queue_bytes: 900, flush_at: 10_000, release: "1.0.0")
    2.times { |i| c.track("event#{i}", note: "e" * 200) }
    c.logger.info("l" * 400)
    assert c.flush
    assert_equal %w[event0 event1], items(rec, "/v1/batch", "batch").map { |e| e["name"] }
    assert_empty logs(rec)
  end

  def test_max_batch_size_caps_a_request_and_halves_after_a_timeout_or_a_reset_until_one_is_accepted
    sizes = []
    failures = [Timeout::Error, Errno::ECONNRESET, Errno::ECONNREFUSED]
    transport = lambda do |_m, url, _h, body, _t|
      next [200, {}, "{}"] unless url.end_with?("/v1/batch")

      sizes << JSON.parse(body.b.start_with?("\x1f\x8b".b) ? Zlib.gunzip(body) : body)["batch"].size
      failure = failures.shift
      failure ? raise(failure) : [202, {}, "{}"]
    end
    c, = client(transport: transport, max_batch_size: 8, flush_at: 10_000)
    20.times { |i| c.track("e#{i}") }
    refute c.flush, "a batch that got no answer is left to the next pass"
    assert_equal [8, 4, 2, 2, 4], sizes, "halved after a timeout and a reset, not a refused connection; whole again once one is accepted"
    assert c.flush
    assert_equal [8, 6], sizes.drop(5), "each failed batch goes again whole"
  end

  def test_a_408_or_a_bare_503_waits_ten_seconds_which_only_an_explicit_flush_lifts
    [408, 503].each do |status|
      clock = Struct.new(:now) { def sleep(seconds) = self.now += seconds }.new(0.0)
      answers = [[status, {}], [503, { "Retry-After" => "30" }]]
      sent = 0
      transport = lambda do |_m, url, *|
        next [200, {}, "{}"] unless url.end_with?("/v1/batch")

        sent += 1
        code, headers = answers.shift || [202, {}]
        [code, headers, "{}"]
      end
      c, = client(transport: transport, clock: clock, flush_at: 10_000)
      c.track("e")
      refute c.flush(100)
      clock.now = 9.5
      c.transport.flush(0.4, background: true)
      assert_equal 1, sent, "the sender waits out the floor"
      refute c.flush(100)
      assert_equal 2, sent, "an explicit flush tries again at once"
      refute c.flush(100)
      assert_equal 2, sent, "a wait the server set holds through a flush"
    end
  end

  def test_an_interval_goes_as_interval_seconds_never_a_number_in_schedule
    c, rec = client
    c.check_in("a", :start, "monitor" => { "schedule" => 3600, "name" => "A" })
    c.check_in("b", :start, monitor: { schedule: "0 3 * * *", interval_seconds: "hourly" })
    c.check_in("c", :start, monitor: { interval_seconds: 90.0, schedule: :daily })
    assert c.flush
    assert_equal [{ "name" => "A", "interval_seconds" => 3600 }, { "schedule" => "0 3 * * *" }, { "interval_seconds" => 90 }],
                 rec.requests.select { |p, _| p == "/v1/check-ins" }.map { |_, b| b["monitor"] }
  end

  def test_tasalio_heartbeats_all_checks_in_every_scheduled_job
    ENV["TASALIO_HEARTBEATS"] = "ALL"
    c, = client
    assert_equal [:all, "hourly-sync"], [c.options[:heartbeats], c.scheduled_heartbeat("Hourly Sync")]
  ensure
    ENV.delete("TASALIO_HEARTBEATS")
  end

  def test_batches_carry_sent_at
    c, rec = client
    c.track("a")
    c.capture_message("b")
    assert c.flush
    %w[/v1/batch /v1/errors].each do |path|
      sent = rec.requests.find { |p, _| p == path }[1]["sent_at"]
      assert_match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z\z/, sent)
    end
  end

  def test_an_html_answer_keeps_the_queue_and_a_flush_does_not_lift_the_wait
    calls = 0
    portal = lambda do |_m, url, *|
      next [200, {}, "{}"] if url.end_with?("/v1/config")

      calls += 1
      [200, { "content-type" => "text/html; charset=utf-8" }, "<html>Sign in</html>"]
    end
    c, = client(transport: portal, logger: ::Logger.new(nil))
    c.track("kept")
    c.capture_message("kept too")
    refute c.flush
    refute c.flush
    assert_equal 1, calls, "one answer from the portal, then nothing until the wait is over"
  end

  def test_a_caller_timestamp_is_sent_as_given
    c, rec = client
    at = Time.utc(2026, 12, 1, 9, 30, 0.123r)
    c.track("a", {}, timestamp: at)
    c.track("b", {}, timestamp: "2026-12-01T09:30:00.123Z")
    c.track("c", {}, timestamp: "yesterday", event_id: "not-a-uuid")
    c.capture_message("d", timestamp: at)
    assert c.flush
    events = items(rec, "/v1/batch", "batch")
    assert_equal ["2026-12-01T09:30:00.123Z"] * 2, events.first(2).map { |e| e["timestamp"] }
    refute_equal "yesterday", events[2]["timestamp"]
    assert_match(/\A\h{8}-/, events[2]["event_id"])
    assert_equal "2026-12-01T09:30:00.123Z", rec.errors.first["timestamp"]
  end

  def test_the_error_valve_caps_one_shape_a_minute_across_actors
    c, rec = client(max_errors_per_minute: 3)
    10.times { |i| c.capture_exception(RuntimeError.new("storm"), user_id: "u-#{i}") }
    c.capture_exception(RuntimeError.new("another"))
    assert c.flush
    assert_equal ["storm"] * 3 + ["another"], rec.errors.map { |e| e.dig("exceptions", 0, "value") }
    report = rec.requests.filter_map { |_, b| Hash === b && b.dig("client_report", "discarded") }.flatten
    assert_includes report, { "reason" => "ratelimit", "category" => "error", "quantity" => 7 }
  end

  def test_an_exception_that_was_never_raised_gets_the_capture_sites_stack
    c, rec = client
    c.capture_exception(ArgumentError.new("made, not raised"))
    assert c.flush
    error = rec.errors.first
    assert_equal true, error.dig("mechanism", "synthetic")
    assert_equal "test/hardening_test.rb", error.dig("exceptions", 0, "stack").last["file"]
  end

  def test_source_context_lines_and_their_redaction
    c, rec = client(source_context_lines: 2)
    begin
      api_key = "xyz_sk_4eC39HqLyjWDarjtT1zdp7dc"; raise "context #{api_key.size}"
    rescue StandardError => e
      c.capture_exception(e)
    end
    none, other = client(source_context_lines: 0)
    none.capture_exception(e)
    assert c.flush && none.flush
    frame = rec.errors.first.dig("exceptions", 0, "stack").last
    assert_equal [2, 2], [frame["pre_context"].size, frame["post_context"].size]
    assert_equal %(      api_key = "[Filtered]"; raise "context \#{api_key.size}"), frame["context_line"]
    refute other.errors.first.dig("exceptions", 0, "stack").last.key?("context_line")
  end

  def test_a_bot_request_makes_no_span_and_its_error_is_still_captured
    c, rec = client
    app = Tasalio::Middleware.new(->(env) { env["PATH_INFO"] == "/boom" ? raise("for a bot") : [200, {}, ["ok"]] }, c)
    env = { "REQUEST_METHOD" => "GET", "HTTP_HOST" => "app.test", "HTTP_USER_AGENT" => "Mozilla/5.0 (compatible; tasalio-uptime/1.0)" }
    app.call(env.merge("PATH_INFO" => "/health"))
    assert_raises(RuntimeError) { app.call(env.merge("PATH_INFO" => "/boom")) }
    app.call(env.merge("PATH_INFO" => "/person", "HTTP_USER_AGENT" => "Mozilla/5.0 Firefox/140"))
    assert c.flush
    assert_equal ["GET"], rec.spans.map { |s| s["name"] }
    assert_equal ["for a bot"], rec.errors.map { |e| e.dig("exceptions", 0, "value") }
  end

  def test_the_middleware_wraps_once_and_reports_the_final_status
    c, rec = client
    depths = []
    statuses = [200, 404, 503]
    inner = lambda do |env|
      depths << caller.size
      [statuses[env["n"] % 3], {}, ["ok"]]
    end
    app = Tasalio::Middleware.new(inner, c)
    2000.times { |n| app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/", "n" => n) }
    assert_equal 1, depths.uniq.size, "2,000 requests run at a constant stack depth"
    assert c.flush
    codes = rec.spans.first(3).map { |s| attrs(s)["http.response.status_code"] }
    assert_equal %w[200 404 503], codes
    assert_equal [0, 0, 2], rec.spans.first(3).map { |s| s.dig("status", "code") }
  end

  def test_logs_carry_the_process_and_the_host_only_when_named
    c, rec = client(server_name: "web-1")
    c.logger.info("hello")
    c.track("a")
    assert c.flush
    resource = rec.requests.find { |p, _| p == "/v1/logs" }[1]["resourceLogs"][0]["resource"]["attributes"].to_h { |a| [a["key"], a["value"].values.first] }
    assert_equal [Process.pid.to_s, "web-1"], resource.values_at("process.pid", "host.name")
    assert_equal "web-1", items(rec, "/v1/batch", "batch").first.dig("context", "$server_name")

    c, rec = client
    c.logger.info("hello")
    assert c.flush
    refute_includes JSON.generate(rec.requests), "host.name"
  end

  def test_log_lines_of_every_kind
    c, rec = client(log_level: :debug)
    c.logger.unknown("odd")
    c.logger.debug(:sym)
    c.logger.info(Object.new)
    c.logger.info('Started GET "/reset?token=t0k3n998877" for 203.0.113.7 at 2026-12-10 09:30:00 +0000')
    begin
      raise ArgumentError, "bad input"
    rescue ArgumentError => e
      c.logger.warn(e)
    end
    assert c.flush
    lines = logs(rec)
    assert_equal [%w[unknown odd], %w[debug sym], ["info", "[Object]"]], lines.first(3).map { |l| [l["severityText"], l.dig("body", "stringValue")] }
    assert_equal 'Started GET "/reset?token=[Filtered]" for [Filtered] at 2026-12-10 09:30:00 +0000', lines[3].dig("body", "stringValue")
    failed = attrs(lines[4])
    assert_equal ["ArgumentError: bad input", "ArgumentError", "bad input"], [lines[4].dig("body", "stringValue"), *failed.values_at("exception.type", "exception.message")]
    assert_includes failed["exception.stacktrace"], "hardening_test.rb"
    assert_empty rec.errors, "a warning that carries an exception is not an error"
  end

  def test_log_level_holds_under_a_broadcast_logger_that_lowers_its_level
    c, rec = client
    c.logger.level = ::Logger::DEBUG
    c.logger.debug("below the floor")
    c.logger.level = ::Logger::ERROR
    c.logger.warn("below the app's own level")
    c.logger.error("sent")
    assert c.flush
    assert_equal ["sent"], logs(rec).map { |l| l.dig("body", "stringValue") }
  end

  def test_spans_from_another_instrumentation_are_filtered_too
    c, rec = client
    c.push_span("traceId" => "a" * 32, "spanId" => "b" * 16, "name" => "GET", "kind" => 3,
                "attributes" => Tasalio.otlp_attributes(
                  "url.full" => "https://user:pw@api.example.com/users/48213?token=abc", "url.query" => "token=secret123",
                  "http.request.header.authorization" => "Bearer abcdefghijklmnop", "http.request.header.x-shop-key" => "k-1",
                  "db.statement" => "SELECT * FROM users WHERE email = 'a@b.co' AND id = 42 AND note = $q$it's$q$",
                  "session.id" => "s-1", "plain" => "x" * 3000
                ))
    assert c.flush
    got = attrs(rec.spans.first)
    assert_equal ["https://api.example.com/users/*", "token=[Filtered]", "[Filtered]", "[Filtered]",
                  "SELECT * FROM users WHERE email = ? AND id = ? AND note = ?", "s-1", 2048],
                 [*got.values_at("url.full", "url.query", "http.request.header.authorization", "http.request.header.x-shop-key",
                                 "db.statement", "session.id"), got["plain"].bytesize]
  end

  def test_sql_literals_of_every_form_are_masked
    sql = %q{SELECT * FROM t WHERE a = 'it''s' AND b = E'\\x' AND c = X'DEAD' AND d = 0xBEEF AND e = 1.5e3 AND f = $$raw$$ AND g = $t$x$t$ AND col1 = "name"}
    assert_equal %q{SELECT * FROM t WHERE a = ? AND b = ? AND c = ? AND d = ? AND e = ? AND f = ? AND g = ? AND col1 = "name"}, Tasalio::Normalize.sql(sql)
    assert_equal %q{SELECT * FROM t WHERE col1 = ?}, Tasalio::Normalize.sql(%q{SELECT * FROM t WHERE col1 = "name"}, quoted: true)
    assert_equal "SELECT ?", Tasalio::Normalize.sql("SELECT $x$ never closed")
  end

  def test_secret_environment_values_are_filtered_and_plain_ones_kept
    keep = ENV.to_h
    ENV.update("BILLING_API_KEY" => "bk-0000-1111-2222", "RETRY_LIMIT_SECRET" => "123456789012", "REGION_NAME" => "eu-central-1-zone")
    c, rec = client
    c.track("configured", note: "key bk-0000-1111-2222 limit 123456789012 in eu-central-1-zone")
    off, other = client(redact_env_values: false)
    off.track("configured", note: "key bk-0000-1111-2222")
    assert c.flush && off.flush
    assert_equal "key [Filtered] limit 123456789012 in eu-central-1-zone", items(rec, "/v1/batch", "batch").first.dig("payload", "note")
    assert_equal "key bk-0000-1111-2222", items(other, "/v1/batch", "batch").first.dig("payload", "note")
  ensure
    ENV.replace(keep)
  end

  def test_a_heartbeat_run_ends_with_the_exit_code_and_carries_the_error
    c, rec = client
    assert_raises(SystemExit) { c.with_heartbeat("exits") { exit 4 } }
    assert_raises(SystemExit) { c.with_heartbeat("exits-clean") { exit } }
    assert_raises(IOError) { c.with_heartbeat("fails", monitor: { name: "Fails", interval_seconds: 3600 }) { raise IOError, "disk full" } }
    assert c.flush
    by = rec.requests.select { |p, _| p == "/v1/check-ins" }.map(&:last).group_by { |b| b["handle"] }
    assert_equal ["fail", 4], by["exits"].last.values_at("status", "exitCode")
    assert_equal ["ok", nil], by["exits-clean"].last.values_at("status", "exitCode")
    start, finish = by["fails"]
    assert_equal({ "name" => "Fails", "interval_seconds" => 3600 }, start["monitor"])
    error = rec.errors.find { |e| e.dig("exceptions", 0, "value") == "disk full" }
    assert_equal ["IOError: disk full", error["event_id"], error["trace_id"], "production"], finish.values_at("output", "eventId", "traceId", "environment")
    assert_equal({ "heartbeat.handle" => "fails", "heartbeat.run_id" => finish["runId"] }, error["tags"])
    assert_equal [false, "job"], error["mechanism"].values_at("handled", "type")
  end

  def test_heartbeats_are_off_in_development_and_the_block_still_runs
    c, rec = client(environment: "development")
    assert_equal 5, c.with_heartbeat("nightly") { 5 }
    refute c.check_in("nightly", :ok)
    beat = c.start_heartbeat("worker")
    assert_nil beat.tick
    assert_nil beat.stop
    assert c.flush
    assert_empty rec.check_ins
    assert_nil Tasalio::Client.new(enabled: false).start_heartbeat("worker").tick
  end

  def test_start_heartbeat_is_one_per_handle_and_stops_at_close
    c, rec = client
    beat = c.start_heartbeat("worker", interval_ms: 30_000)
    assert_same beat, c.start_heartbeat("worker")
    assert c.flush
    assert_equal [%w[worker ok]], rec.check_ins
    assert c.close
    assert_nil c.transport.next_beat
  end

  def test_exit_bang_stays_private_and_ends_the_process_with_its_code
    assert_raises(NoMethodError) { Object.new.exit!(0) }
    _, status = Process.wait2(spawn(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-rtasalio", "-e", "exit!(7)"))
    assert_equal 7, status.exitstatus
  end

  def test_a_pool_thread_that_ran_in_a_request_loses_it_when_the_request_ends
    c, = client
    ready = Queue.new
    go = Queue.new
    worker = nil
    app = lambda do |_|
      c.set_user("req-user")
      worker = Thread.new do
        c.scope # a copy of the request's scope, whose own copy the inner thread then takes
        inner = Thread.new do
          ready << c.scope.user_id
          go.pop
          [c.scope.user_id, c.send(:current_span)]
        end
        inner.value
      end
      ready.pop
      [200, {}, ["ok"]]
    end
    Tasalio::Middleware.new(app, c).call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/")
    go << 1
    assert_equal [nil, nil], worker.value
  end

  def test_an_error_rack_shows_as_a_500_page_is_reported
    c, rec = client
    error = RuntimeError.new("shown by rails")
    app = lambda do |env|
      env["action_dispatch.exception"] = error
      [500, {}, ["oops"]]
    end
    Tasalio::Middleware.new(app, c).call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/")
    assert c.flush
    assert_equal ["shown by rails"], rec.errors.map { |e| e.dig("exceptions", 0, "value") }
  end

  def test_the_apps_error_goes_through_when_capturing_it_fails
    c, = client(logger: ::Logger.new(nil))
    c.define_singleton_method(:build) { |*| raise "sdk bug" }
    error = RuntimeError.new("the app's")
    assert_same error, assert_raises(RuntimeError) { Tasalio::Middleware.new(->(_) { raise error }, c).call("REQUEST_METHOD" => "GET") }
    assert_same error, assert_raises(RuntimeError) { c.job("J", "test", "q", nil) { raise error } }
  end

  def test_nothing_new_is_taken_after_ingest_refuses_the_key
    calls = 0
    refuse = lambda do |_m, url, *|
      next [200, {}, "{}"] if url.end_with?("/v1/config")

      calls += 1
      [401, { "content-type" => "application/json" }, '{"error":"invalid_api_key"}']
    end
    c, = client(transport: refuse, logger: ::Logger.new(nil))
    c.track("first")
    refute c.flush
    refute c.active?
    c.track("second")
    c.capture_message("third")
    c.flush
    assert_equal 1, calls
  end

  def test_an_environment_value_with_invalid_bytes_leaves_the_others_filtered
    keep = ENV.to_h
    ENV.update("BROKEN_TOKEN" => "\xFF\xFE not utf-8 at all", "BILLING_API_KEY" => "bk-0000-1111-2222")
    c, rec = client
    c.track("configured", note: "key bk-0000-1111-2222")
    assert c.flush
    assert_equal "key [Filtered]", items(rec, "/v1/batch", "batch").first.dig("payload", "note")
  ensure
    ENV.replace(keep)
  end

  def test_what_before_track_adds_to_the_context_is_redacted
    c, rec = client(before_track: ->(e) { e.merge("context" => e["context"].merge("note" => "paid with xyz_sk_4eC39HqLyjWDarjtT1zdp7dc")) })
    c.track("paid")
    assert c.flush
    assert_equal "paid with [Filtered]", items(rec, "/v1/batch", "batch").first.dig("context", "note")
  end

  def test_a_binary_id_is_read_as_utf8_or_refused_and_the_record_still_goes
    c, rec = client(logger: ::Logger.new(nil))
    c.with_scope do
      c.set_user("caf\xC3\xA9".b)
      c.track("valid")
      c.set_user(nil)
      c.set_user("\xFF\xFE".b)
      c.track("invalid")
    end
    assert c.flush
    assert_equal [%w[valid café], ["invalid", nil]], items(rec, "/v1/batch", "batch").map { |e| e.values_at("name", "user_id") }
  end

  def test_in_app_is_the_root_directory_and_never_a_sibling_or_ruby_itself
    in_app = ->(path, root) { Tasalio::Errors.frame("#{path}:1:in 'x'", root, {}, 0)["in_app"] }
    assert in_app.call("/srv/app/lib/a.rb", "/srv/app")
    refute in_app.call("/srv/app_old/lib/a.rb", "/srv/app")
    assert in_app.call("/app/a.rb", "/")
    refute in_app.call("#{RbConfig::CONFIG["rubylibprefix"]}/3.4.0/set.rb", "/")
  end

  def test_client_monitor_is_with_heartbeat
    c, rec = client
    assert_equal 3, c.monitor("nightly") { 3 }
    assert c.flush
    assert_equal [%w[nightly start], %w[nightly ok]], rec.check_ins
  end

  def test_drops_counted_from_many_threads_are_all_reported
    c, = client
    8.times.map { Thread.new { 5000.times { c.transport.count("invalid", :event) } } }.each(&:join)
    assert_equal({ %w[invalid event] => 40_000 }, c.transport.instance_variable_get(:@reports))
  end

  def test_records_out_of_attempts_leave_the_queue_together
    failing = ->(_m, url, *) { url.end_with?("/v1/config") ? [200, {}, "{}"] : [500, {}, "{}"] }
    c, = client(transport: failing, logger: ::Logger.new(nil), flush_at: 20_000)
    10_000.times { |i| c.track("e#{i}") }
    waiting, spent = c.transport.instance_variable_get(:@queues)[:event].partition.with_index { |_, n| n < 1000 }
    waiting.each { |i| i.floor_at = i.next_at = Float::INFINITY }
    spent.each { |i| i.attempts = Tasalio::Transport::MAX_ATTEMPTS - 1 }
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    c.flush(5000)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t, :<, 0.25, "one pass over the queue, not one per record"
    assert_equal 9000, c.transport.instance_variable_get(:@reports)[%w[send_error event]]
  end

  def test_a_later_config_that_lifts_a_restriction_gives_back_the_codes_values
    clock = Struct.new(:now) { def sleep(s) = self.now += s }.new(0.0)
    configs = [{ "services" => { "events" => false }, "event_sample_rate" => 0.1 }, { "event_sample_rate" => 0.9 }, {}]
    rec = Recorder.new
    transport = lambda do |m, url, h, body, t|
      next [200, { "cache-control" => "max-age=120" }, JSON.generate(configs.shift || {})] if url.end_with?("/v1/config")

      rec.call(m, url, h, body, t)
    end
    c = Tasalio::Client.new(key: "tsl_sk_test", host: "https://ingest.test", transport: transport, clock: clock, event_sample_rate: 0.5)
    rates = 3.times.map do
      c.instance_variable_get(:@config).join
      rate = c.options.values_at(:events, :event_sample_rate)
      clock.now += 120
      c.active?
      rate
    end
    assert_equal [[false, 0.1], [true, 0.5], [true, 0.5]], rates
  end

  def test_repeated_baggage_and_cookie_headers_are_joined
    c, = client
    devices = [{ headers: { "baggage" => ["vendor=1", "tasalio.device_id=d%201"] } },
               { headers: { "cookie" => ["a=1", "tsl_did=d-2"] } },
               { "HTTP_COOKIE" => "theme=dark, tsl_did=d-3" }].map { |r| c.scope_from_request(r).device_id }
    assert_equal ["d 1", "d-2", "d-3"], devices
  end
end
