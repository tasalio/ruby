# frozen_string_literal: true

require_relative "helper"

# The table fixtures: the transport's response decisions, trait parsing, deterministic sampling and privacy.
class TablesTest < Minitest::Test
  FIXTURES = File.expand_path("../spec/fixtures", __dir__)

  def self.cases(file) = JSON.parse(File.read("#{FIXTURES}/#{file}.json"))["cases"]

  CONTRACTS = File.expand_path("../spec/contracts", __dir__)
  CAPS = JSON.parse(File.read(File.expand_path("../tasalio-spec.json", __dir__)))["capabilities"]

  def self.contract(file) = JSON.parse(File.read("#{CONTRACTS}/#{file}.json"))

  # The rows a fault mode plays are run against a socket in faults_test.rb.
  cases("responses").reject { |c| c["fault"] }.each do |c|
    define_method("test_response: #{c["name"]}") do
      now = Time.now
      headers = (c["headers"] || {}).transform_values do |v|
        v.sub(/<<now\+(\d+)s as HTTP-date>>/) { (now + Regexp.last_match(1).to_i).httpdate }
      end
      d = Tasalio::Transport.decide(c["endpoint"] || "/v1/batch", c["status"], headers, c["body"], now)
      assert_equal c["action"], d[:action].to_s
      assert_equal c["wait"], d[:network] ? "network" : d[:wait] || "escalating" if c.key?("wait")
      assert_equal c["action"] == "retry" && !d[:network] && !headers.key?("Retry-After"), !!d[:local], "a wait no header set is local"
      assert_equal c["categories"], d[:categories] if c.key?("categories")
      assert_equal "disableGzip", d[:degrade].to_s.gsub(/_(\w)/) { Regexp.last_match(1).upcase } if c.key?("degrade")
      assert_equal c["billing"], d[:billing] if c.key?("billing")
    end
  end

  def test_a_401_or_403_without_ingests_envelope_is_a_network_failure
    [401, 403].each do |status|
      d = Tasalio::Transport.decide("/v1/errors", status, { "content-type" => "text/plain" }, nil)
      assert_equal [:retry, true], d.values_at(:action, :network)
    end
  end

  def test_an_otlp_403_holds_logs_and_spans_for_an_hour
    d = Tasalio::Transport.decide("/v1/traces", 403, {}, nil)
    assert_equal [:hold, 3600, %w[log span]], d.values_at(:action, :wait, :categories)
  end

  def test_spec_is_the_vendored_spec_version
    assert_equal File.read(File.expand_path("../spec/VERSION", __dir__)).strip, Tasalio::SPEC
  end

  # The server's contracts, held as literals in the SDK: a spec sync that changes one fails here.
  def test_the_redaction_contracts_are_the_sdks_own
    patterns = self.class.contract("redact-patterns")
    assert_equal patterns["mask"], Tasalio::Redact::FILTERED
    assert_equal patterns["minBytes"], Tasalio::Redact::MIN_BYTES
    assert_equal patterns["patterns"].map { |p| p.values_at("name", "pattern", "flags", "replace", "check") },
                 Tasalio::Redact::PATTERNS
    assert_equal self.class.contract("redacted-keys").values.grep(Array).first, Tasalio::Redact::KEYS
    assert_equal self.class.contract("bot-user-agents")["substrings"], Tasalio::Client::BOTS
    assert_equal self.class.contract("inbound-filter")["denyMessageSubstrings"], Tasalio::Client::NOISE
    assert_equal self.class.contract("limits").dig("otlp", "longValueKeys"), Tasalio::Client::LONG_VALUES
  end

  cases("traits").each do |c|
    define_method("test_traits: #{c["name"]}") do
      input = c["in"].transform_values { |v| v.is_a?(Hash) ? v.transform_values { |x| x.is_a?(String) ? expand(x) : x } : v }
      set, once, unset, drops = Tasalio::Normalize.traits(input["$set"], input["$set_once"], input["$unset"])
      out = c["out"]
      assert_equal out["set"].transform_values { |v| expand(v) }, set.transform_values { |v| JSON.generate(v) }
      assert_equal out["setOnce"], once.transform_values { |v| JSON.generate(v) }
      assert_equal out["unset"], unset
      assert_equal out["drops"].sort_by(&:to_s), drops.sort_by(&:to_s)
    end
  end

  SKIPPED = JSON.parse(File.read(File.expand_path("../tasalio-spec.json", __dir__)))["skipped"]

  def self.pattern(entry) = (m = %r{\A/(.*)/(i?)\z}.match(entry)) ? Regexp.new(m[1], m[2] == "i") : entry

  cases("privacy").select { |c| CAPS.include?(c["capability"]) }.each do |c|
    define_method("test_privacy: #{c["name"]}") do
      skip SKIPPED[c["name"]] if SKIPPED.key?(c["name"])
      redact = Tasalio::Redact.new(c.fetch("redactedKeys", []).map { |k| self.class.pattern(k) }, c.fetch("redactValues", []))
      if (framework = c["framework"])
        assert_equal "rails", framework["name"]
        require "rails"
        require "tasalio/rails"
        redact.add(Tasalio::Rails.filters(framework["list"].map { |k| self.class.pattern(k) }))
      end
      case c["kind"]
      when "headers" then assert_equal c["out"], Tasalio::Normalize.headers(c["in"], c["sendDefaultPii"], redact)
      when "path" then assert_equal c["out"], Tasalio::Normalize.path(c["in"])
      when "url" then assert_equal c["out"], Tasalio::Normalize.url(c["in"])
      when "text" then assert_equal c["out"], redact.text(c["in"])
      when "key" then assert_equal c["filtered"], redact.key?(c["in"])
      else flunk "unknown privacy kind #{c["kind"]}"
      end
    end
  end

  def expand(value)
    value.sub(/\A<<(\d+) x( quoted)?>>\z/) { $2 ? JSON.generate("x" * $1.to_i) : "x" * $1.to_i }
  end

  def test_sampling
    self.class.cases("sampling").each { |c| assert_in_delta c["hash"], Tasalio::Normalize.fnv(c["unit"]), 1e-12, c["unit"] }
  end
end
