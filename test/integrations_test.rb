# frozen_string_literal: true

require_relative "helper"
require "sidekiq"
require "sidekiq-cron"
require "opentelemetry/sdk"

# Sidekiq middleware, sidekiq-cron heartbeats and an existing OpenTelemetry setup, without Redis or a collector.
class IntegrationsTest < Minitest::Test
  class Recorder
    attr_reader :requests

    def initialize = @requests = []

    def call(method, url, _headers, body, _timeout)
      body = Zlib.gunzip(body) if body&.b&.start_with?("\x1f\x8b".b)
      @requests << [method, URI(url).path, body && body.start_with?("{") ? JSON.parse(body) : body]
      [URI(url).path.start_with?("/v1/batch", "/v1/errors") ? 202 : 200, {}, "{}"]
    end

    def errors = @requests.select { |_, p, _| p == "/v1/errors" }.flat_map { |_, _, b| b["errors"] }
    def spans = @requests.select { |_, p, _| p == "/v1/traces" }.flat_map { |_, _, b| b["resourceSpans"][0]["scopeSpans"][0]["spans"] }
    def check_ins = @requests.select { |_, p, _| p == "/v1/check-ins" }.map { |_, _, b| b }
  end

  RECORDER = Recorder.new
  ENV["OTEL_TRACES_EXPORTER"] = "none"
  OpenTelemetry::SDK.configure
  Tasalio.init(key: "tsl_sk_test", host: "https://ingest.test", transport: RECORDER, flush_interval_ms: 60_000,
               heartbeats: { "Nightly Sync (EU)" => true, "ticker" => true }, disabled_integrations: ["uncaught"])

  class HardWorker
    include Sidekiq::Job
  end

  def setup = RECORDER.requests.clear

  def attr(span, key) = span["attributes"].find { |a| a["key"] == key }&.dig("value")&.values&.first

  def test_sidekiq_carries_identity_and_trace_and_captures_the_failure
    job = { "class" => "IntegrationsTest::HardWorker", "args" => [] }
    Tasalio.with_scope do
      Tasalio.set_user("u-5")
      Tasalio::Sidekiq::ClientMiddleware.new.call(HardWorker, job, "default", nil) { nil }
    end
    assert_equal "u-5", job.dig("tasalio", "user_id")
    error = assert_raises(RuntimeError) do
      Tasalio::Sidekiq::ServerMiddleware.new.call(HardWorker.new, job, "default") do
        Tasalio.track("worked")
        raise "worker broke"
      end
    end
    assert_equal "worker broke", error.message
    assert Tasalio.flush
    e = RECORDER.errors.find { |x| x.dig("exceptions", 0, "value") == "worker broke" }
    assert_equal ["u-5", "job", false], [e["user_id"], e.dig("mechanism", "type"), e.dig("mechanism", "handled")]
  end

  def test_what_sidekiq_rescues_outside_a_job_is_reported
    Tasalio::Sidekiq::ERROR_HANDLER.call(RuntimeError.new("fetch broke"), { context: "Fetcher" }, nil)
    assert Tasalio.flush
    e = RECORDER.errors.find { |x| x.dig("exceptions", 0, "value") == "fetch broke" }
    assert_equal "Fetcher", e.dig("tags", "sidekiq.context")
  end

  def test_sidekiq_cron_runs_send_heartbeats
    job = { "class" => "IntegrationsTest::HardWorker", "args" => [] }
    Tasalio.scheduled("Nightly Sync (EU)", "every day at 3am") { Tasalio::Sidekiq::ClientMiddleware.new.call(HardWorker, job, "default", nil) { nil } }
    monitor = { "name" => "Nightly Sync (EU)", "schedule" => "0 3 * * *" }
    assert_equal ["Nightly Sync (EU)", monitor], job["tasalio"].values_at("heartbeat", "monitor")
    assert_equal 7, Tasalio::Sidekiq::ServerMiddleware.new.call(HardWorker.new, job, "default") { 7 }
    assert Tasalio.flush
    start, finish = RECORDER.check_ins
    assert_equal ["nightly-sync-eu-", "start", monitor], start.values_at("handle", "status", "monitor")
    assert_equal ["nightly-sync-eu-", "ok", nil, start["runId"]], finish.values_at("handle", "status", "monitor", "runId")
    assert_kind_of Integer, finish["durationMs"]
    assert_includes Sidekiq::Cron::Job.ancestors, Tasalio::Sidekiq::CronJob
  end

  def test_a_scheduled_job_the_app_did_not_name_gets_no_heartbeat
    job = { "class" => "IntegrationsTest::HardWorker", "args" => [] }
    Tasalio.scheduled("hourly cleanup", "0 * * * *") { Tasalio::Sidekiq::ClientMiddleware.new.call(HardWorker, job, "default", nil) { nil } }
    assert_nil job.dig("tasalio", "heartbeat")
    Tasalio::Sidekiq::ServerMiddleware.new.call(HardWorker.new, job, "default") { nil }
    assert Tasalio.flush
    assert_empty RECORDER.check_ins
  end

  def test_a_job_scheduled_more_often_than_once_a_minute_gets_no_heartbeat
    job = { "class" => "IntegrationsTest::HardWorker", "args" => [] }
    Tasalio.scheduled("ticker", "*/10 * * * * *") { Tasalio::Sidekiq::ClientMiddleware.new.call(HardWorker, job, "default", nil) { nil } }
    assert_nil job.dig("tasalio", "heartbeat")
    Tasalio::Sidekiq::ServerMiddleware.new.call(HardWorker.new, job, "default") { nil }
    assert Tasalio.flush
    assert_empty RECORDER.check_ins
  end

  def test_an_existing_opentelemetry_setup_is_kept_and_its_spans_carry_identity
    tracer = OpenTelemetry.tracer_provider.tracer("app")
    Tasalio.with_scope do
      Tasalio.set_user("u-otel")
      tracer.in_span("checkout", attributes: { "api_key" => "k1" }) { Tasalio.capture_message("inside otel") }
    end
    assert Tasalio.flush
    span = RECORDER.spans.find { |s| s["name"] == "checkout" }
    assert_equal ["u-otel", "[Filtered]"], [attr(span, "user.id"), attr(span, "api_key")]
    error = RECORDER.errors.find { |x| x.dig("exceptions", 0, "value") == "inside otel" }
    assert_equal span["traceId"], error["trace_id"], "errors link to the OpenTelemetry trace"
  end

  def test_opentelemetry_span_urls_lose_token_segments_and_secrets
    url = "https://x.test/reset/abcdef0123456789abcdef?token=secret123&card=4111111111111111"
    OpenTelemetry.tracer_provider.tracer("app").in_span(
      "GET reset", attributes: { "url.full" => url, "http.url" => url, "url.path" => "/reset/abcdef0123456789abcdef",
                                 "http.target" => "/reset/abcdef0123456789abcdef?token=secret123", "url.query" => "token=secret123&card=4111111111111111" }
    ) { nil }
    assert Tasalio.flush
    span = RECORDER.spans.find { |s| s["name"] == "GET reset" }
    assert_equal ["https://x.test/reset/*", "https://x.test/reset/*", "/reset/*", "/reset/*", "token=[Filtered]&card=[Filtered]"],
                 %w[url.full http.url url.path http.target url.query].map { |k| attr(span, k) }
  end
end
