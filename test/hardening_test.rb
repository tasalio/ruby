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
               disabled_integrations: ["uncaught"])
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

  # Deprecated in 0.3.0: the hash names the only scheduled jobs that check in, each with its token.
  def test_the_heartbeats_hash_still_maps_scheduled_jobs_to_tokens
    c, rec = client(heartbeats: { "nightly" => TOKEN }, logger: ::Logger.new(nil))
    assert_equal [TOKEN, nil], [c.scheduled_heartbeat("nightly"), c.scheduled_heartbeat("hourly")]
    assert_equal 1, c.job("NightlyJob", "sidekiq", "default", { "heartbeat" => "nightly" }) { 1 }
    assert_equal 2, c.job("HourlyJob", "sidekiq", "default", { "heartbeat" => "hourly" }) { 2 }
    assert c.flush
    assert_equal ["/v1/check-ins/#{TOKEN}/start", "/v1/check-ins/#{TOKEN}"], rec.pings.map { |p| p.split("?").first }
  end

  def test_the_hundred_and_first_waiting_ping_is_dropped_and_the_newest_at_that
    c, rec = client(transport: ->(*) { sleep 0.2; [503, {}, ""] }, logger: ::Logger.new(nil))
    results = 105.times.map { |i| c.check_in("job-#{i}", :ok) }
    assert_operator results.count(true), :<=, 101, "one may already be with the sender"
    assert results.first(100).all?
    refute results.last
    c.close(50)
    assert_empty rec.check_ins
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
end
