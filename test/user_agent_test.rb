# frozen_string_literal: true

require_relative "helper"

class UserAgentTest < Minitest::Test
  def test_every_request_names_the_sdk_and_only_pings_go_without_the_bearer_key
    sent = Queue.new
    transport = ->(_m, url, headers, _b, _t) { sent << [URI(url).path, headers["User-Agent"], headers["Authorization"]]; [202, {}, "{}"] }
    client = Tasalio::Client.new(key: "tsl_sk_test", host: "https://ingest.test", transport: transport,
                                 flush_interval_ms: 60_000, disabled_integrations: ["uncaught"])
    client.capture_exception(RuntimeError.new("boom"))
    client.track("signed_up")
    client.logger.info("hello")
    client.start_span("work") { nil }
    client.check_in("nightly")
    client.check_in("0123456789abcdef0123456789abcdef")
    assert client.flush
    client.instance_variable_get(:@config).join(5)
    seen = Array.new(sent.size) { sent.pop }
    token = "/v1/check-ins/0123456789abcdef0123456789abcdef"
    assert_equal ["/v1/batch", "/v1/check-ins", token, "/v1/config", "/v1/errors", "/v1/logs", "/v1/traces"], seen.map(&:first).uniq.sort
    assert_equal ["tasalio-ruby/#{Tasalio::VERSION}"], seen.map { |s| s[1] }.uniq
    keys = %w[/v1/batch /v1/check-ins /v1/config /v1/errors /v1/logs /v1/traces].map { |p| [p, "Bearer tsl_sk_test"] } + [[token, nil]]
    assert_equal keys.sort_by(&:first), seen.map { |p, _, auth| [p, auth] }.uniq.sort_by(&:first)
  end
end
