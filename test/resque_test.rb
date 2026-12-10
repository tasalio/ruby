# frozen_string_literal: true

require_relative "helper"
require "resque"
require "active_job"
require "active_job/queue_adapters/resque_adapter"

# Resque without Redis: a job is pushed through a recording store and performed as the worker's child performs it.
class ResqueTest < Minitest::Test
  class Store
    attr_reader :pushed

    def push_to_queue(_queue, encoded) = @pushed = encoded
  end

  class BrokenJob
    def self.perform(order) = raise("resque broke #{order}")
  end

  READER, WRITER = IO.pipe
  SENT = lambda do |_method, url, _headers, body, _timeout|
    body = Zlib.gunzip(body) if body&.b&.start_with?("\x1f\x8b".b)
    WRITER.puts(JSON.generate([URI(url).path, body])) if body
    [202, {}, "{}"]
  end
  Tasalio.init(key: "tsl_sk_test", host: "https://ingest.test", transport: SENT, flush_interval_ms: 60_000,
               disabled_integrations: ["uncaught"])
  Resque.instance_variable_set(:@data_store, STORE = Store.new)
  ActiveJob::Base.logger = Logger.new(nil)

  def job(order)
    Tasalio.with_scope do
      Tasalio.set_user("u-7")
      Resque::Job.create("billing", BrokenJob, order)
    end
    Resque::Job.new("billing", Resque.decode(STORE.pushed))
  end

  def sent
    seen = []
    seen << JSON.parse(READER.gets).then { |path, body| [path, JSON.parse(body)] } while READER.wait_readable(0.2)
    seen
  end

  def check(seen, order)
    error = seen.filter_map { |path, body| body["errors"]&.first if path == "/v1/errors" }.first
    assert_equal ["resque broke #{order}", "u-7", "job", false],
                 [error.dig("exceptions", 0, "value"), error["user_id"], *error["mechanism"].values_at("type", "handled")]
    assert_equal({ "class" => "ResqueTest::BrokenJob", "queue" => "billing" }, error.dig("context", "job"))
    span = seen.filter_map { |path, body| body.dig("resourceSpans", 0, "scopeSpans", 0, "spans", 0) if path == "/v1/traces" }.first
    system = span["attributes"].find { |a| a["key"] == "messaging.system" }
    assert_equal ["ResqueTest::BrokenJob", 5, "resque"], [span["name"], span["kind"], system.dig("value", "stringValue")]
  end

  def test_a_job_carries_the_enqueuing_scope_and_is_sent_before_perform_returns
    assert_raises(RuntimeError) { job(42).perform }
    check(sent, 42)
  end

  # The worker's child leaves through exit!, which runs no exit hook: what the job queued has to be gone by then.
  if Process.respond_to?(:fork)
    def test_a_forked_child_that_leaves_through_exit_bang_loses_nothing
      queued = job(43)
      Process.wait(fork do
        begin
          queued.perform
        rescue RuntimeError
          nil
        end
        exit!(0)
      end)
      check(sent, 43)
    end
  end

  class MailJob < ActiveJob::Base
    def perform = Tasalio.track("inside the wrapper")
  end

  def test_an_active_job_wrapper_is_left_to_active_job_and_still_flushed
    payload = { "class" => "ActiveJob::QueueAdapters::ResqueAdapter::JobWrapper", "args" => [MailJob.new.serialize] }
    Resque::Job.new("default", payload).perform
    seen = sent
    assert_equal ["inside the wrapper"], seen.filter_map { |path, body| body["batch"]&.first&.fetch("name") if path == "/v1/batch" }
    assert_empty seen.select { |path, _| path == "/v1/traces" }
  end
end
