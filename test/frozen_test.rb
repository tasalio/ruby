# frozen_string_literal: true

require_relative "helper"

# Globals that cannot be patched (hostile.json "globals that cannot be patched"): init survives, the rest installs.
class FrozenTest < Minitest::Test
  def test_a_frozen_net_http_is_skipped_with_a_log_and_the_rest_works
    lines = []
    logger = Object.new
    %i[debug info warn error].each { |l| logger.define_singleton_method(l) { |m| lines << [l, m] } }
    Net::HTTP.freeze
    sent = []
    client = Tasalio.init(key: "tsl_sk_test", host: "https://ingest.test", logger: logger, flush_interval_ms: 60_000,
                          disabled_integrations: ["uncaught"],
                          transport: ->(_m, url, _h, _b, _t) { sent << URI(url).path; [202, {}, "{}"] })
    assert client.active?
    refute_includes Net::HTTP.ancestors, Tasalio::NetHTTP
    assert lines.any? { |l, m| l == :warn && m.include?("net_http") }, lines.inspect
    Tasalio.track("still_fine")
    Tasalio.capture_exception(RuntimeError.new("boom"))
    assert Tasalio.flush
    assert_equal ["/v1/batch", "/v1/errors"], sent.reject { |p| p == "/v1/config" }.sort
  end
end
