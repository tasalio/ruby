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
    def check_ins = @requests.select { |_, p, _| p.start_with?("/v1/check-ins/") }.map { |_, p, _| p }
  end

  RECORDER = Recorder.new
  ENV["OTEL_TRACES_EXPORTER"] = "none"
  OpenTelemetry::SDK.configure
  Tasalio.init(key: "tsl_sk_test", host: "https://ingest.test", transport: RECORDER, flush_interval_ms: 60_000,
               heartbeats: { "nightly" => "tok-nightly" }, disabled_integrations: ["uncaught"])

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

  def test_sidekiq_cron_runs_send_heartbeats
    job = { "class" => "IntegrationsTest::HardWorker", "args" => [] }
    Tasalio.scheduled("nightly") { Tasalio::Sidekiq::ClientMiddleware.new.call(HardWorker, job, "default", nil) { nil } }
    assert_equal "nightly", job.dig("tasalio", "heartbeat")
    assert_equal 7, Tasalio::Sidekiq::ServerMiddleware.new.call(HardWorker.new, job, "default") { 7 }
    assert Tasalio.flush
    assert_equal ["/v1/check-ins/tok-nightly/start", "/v1/check-ins/tok-nightly"], RECORDER.check_ins.map { |p| p.split("?").first }
    assert_includes Sidekiq::Cron::Job.ancestors, Tasalio::Sidekiq::CronJob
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
end
