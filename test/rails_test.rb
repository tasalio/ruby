# frozen_string_literal: true

require_relative "helper"
ENV["DATABASE_URL"] = "sqlite3::memory:"
require "rails"
require "action_controller/railtie"
require "active_job/railtie"
require "active_record/railtie"
require "rack/mock"
require "tmpdir"
require "tasalio/rails"

# One small Rails app in-process: the Railtie, Rails.error, the request scope, Warden, ActiveJob, logs and spans.
class RailsTest < Minitest::Test
  class Recorder
    attr_reader :requests

    def initialize = @requests = []

    def call(_method, url, _headers, body, _timeout)
      @requests << [URI(url).path, JSON.parse(body.b.start_with?("\x1f\x8b".b) ? Zlib.gunzip(body) : body)] if body
      path = URI(url).path
      [path == "/v1/batch" || path == "/v1/errors" ? 202 : 200, {}, "{}"]
    end

    def items(path, key) = @requests.select { |p, _| p == path }.flat_map { |_, b| b[key] || [] }
    def logs = @requests.select { |p, _| p == "/v1/logs" }.flat_map { |_, b| b["resourceLogs"][0]["scopeLogs"][0]["logRecords"] }
    def spans = @requests.select { |p, _| p == "/v1/traces" }.flat_map { |_, b| b["resourceSpans"][0]["scopeSpans"][0]["spans"] }
  end

  RECORDER = Recorder.new
  User = Struct.new(:id)

  class FakeWarden
    def initialize(user) = @user = user
    def user(*) = @user
  end

  class App < Rails::Application
    config.root = File.expand_path("..", __dir__)
    config.eager_load = false
    config.logger = ActiveSupport::Logger.new(nil)
    config.secret_key_base = "x" * 64
    config.hosts.clear
    config.active_job.queue_adapter = :inline
    config.action_dispatch.show_exceptions = :all
    config.consider_all_requests_local = false
    config.active_support.deprecation = :silence
  end

  class ReportJob < ActiveJob::Base
    def perform(fail)
      Tasalio.logger.info("in job")
      raise ArgumentError, "job broke" if fail
    end
  end

  class ThingsController < ActionController::Base
    def show
      Tasalio.track("viewed")
      Rails.logger.info("showing #{params[:id]}")
      ActiveRecord::Base.connection.select_value("SELECT 42 WHERE 'secret' = 'secret'")
      ReportJob.perform_later(false)
      raise "boom #{params[:id]}" if params[:id] == "bad"

      render plain: "ok"
    end
  end

  Tasalio.init(key: "tsl_sk_test", host: "https://ingest.test", transport: RECORDER, flush_interval_ms: 60_000,
               disabled_integrations: ["uncaught"]) # minitest runs in at_exit, after our close
  App.initialize!
  App.routes.draw { get "/things/:id", to: "rails_test/things#show" }

  def setup
    RECORDER.requests.clear
  end

  def get(path, env = {})
    Rack::MockRequest.new(App).get(path, env)
  end

  def test_request_error_is_reported_once_with_route_controller_and_user
    response = get("/things/bad", "warden" => FakeWarden.new(User.new(7)))
    assert_equal 500, response.status
    assert Tasalio.flush
    errors = RECORDER.items("/v1/errors", "errors")
    assert_equal 1, errors.count { |e| e.dig("exceptions", 0, "value") == "boom bad" }, errors.inspect
    e = errors.find { |x| x.dig("exceptions", 0, "value") == "boom bad" }
    assert_equal({ "type" => "framework", "handled" => false, "synthetic" => false }, e["mechanism"])
    assert_equal "7", e["user_id"]
    assert_equal "/things/:id", e.dig("request", "route")
    assert_equal "rails_test/things", e.dig("request", "controller")
    assert_equal "/things/:id", e.dig("context", "$route")
    assert e.dig("exceptions", 0, "stack").last["in_app"]
  end

  def test_event_log_and_spans_carry_the_request
    get("/things/1", "HTTP_BAGGAGE" => "tasalio.device_id=d-1", "warden" => FakeWarden.new(User.new(9)))
    assert Tasalio.flush
    event = RECORDER.items("/v1/batch", "batch").find { |x| x["name"] == "viewed" }
    assert_equal %w[9 d-1], [event["user_id"], event["device_id"]]
    log = RECORDER.logs.find { |l| l.dig("body", "stringValue") == "showing 1" }
    refute_nil log, RECORDER.logs.map { |l| l["body"] }.inspect
    server = RECORDER.spans.find { |s| s["kind"] == 2 }
    assert_equal "GET /things/:id", server["name"]
    assert_equal log["traceId"], server["traceId"]
    sql = RECORDER.spans.find { |s| s["attributes"].any? { |a| a["key"] == "db.query.text" } }
    text = sql["attributes"].find { |a| a["key"] == "db.query.text" }.dig("value", "stringValue")
    assert_equal "SELECT ? WHERE ? = ?", text
    job = RECORDER.spans.find { |s| s["kind"] == 5 }
    assert_equal server["traceId"], job["traceId"], "the job continues the request's trace"
    job_log = RECORDER.logs.find { |l| l.dig("body", "stringValue") == "in job" }
    assert_equal "9", job_log["attributes"].find { |a| a["key"] == "user.id" }.dig("value", "stringValue")
  end

  def test_active_job_failure_is_captured_once_as_a_job_error
    assert_raises(ArgumentError) { ReportJob.perform_now(true) }
    assert Tasalio.flush
    errors = RECORDER.items("/v1/errors", "errors").select { |e| e.dig("exceptions", 0, "value") == "job broke" }
    assert_equal 1, errors.size
    assert_equal "job", errors[0].dig("mechanism", "type")
  end

  def test_rails_error_handle_is_a_handled_warning
    Rails.error.handle(KeyError) { raise KeyError, "missing thing" }
    assert Tasalio.flush
    e = RECORDER.items("/v1/errors", "errors").find { |x| x.dig("exceptions", 0, "value") == "missing thing" }
    assert_equal ["warning", true], [e["level"], e.dig("mechanism", "handled")]
  end

  def test_logger_error_with_an_exception_is_also_an_error
    Rails.logger.error(IOError.new("disk gone"))
    assert Tasalio.flush
    assert RECORDER.items("/v1/errors", "errors").any? { |x| x.dig("exceptions", 0, "value") == "disk gone" && x.dig("mechanism", "type") == "logger" }
  end

  def test_not_found_is_not_an_error
    get("/nowhere")
    assert Tasalio.flush
    assert_empty RECORDER.items("/v1/errors", "errors")
  end

  def test_install_generator_writes_the_initializer
    require "rails/generators"
    require "generators/tasalio/install/install_generator"
    Dir.mktmpdir do |dir|
      Tasalio::Generators::InstallGenerator.start([], destination_root: dir, quiet: true)
      body = File.read(File.join(dir, "config/initializers/tasalio.rb"))
      assert_includes body, 'Tasalio.init('
      assert_includes body, 'ENV["TASALIO_KEY"]'
    end
  end
end
