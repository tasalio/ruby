# frozen_string_literal: true

require_relative "helper"

# The table fixtures: the transport's response decisions, trait parsing, deterministic sampling and privacy.
class TablesTest < Minitest::Test
  FIXTURES = File.expand_path("../spec/fixtures", __dir__)

  def self.cases(file) = JSON.parse(File.read("#{FIXTURES}/#{file}.json"))["cases"]

  cases("responses").each do |c|
    define_method("test_response: #{c["name"]}") do
      now = Time.now
      headers = (c["headers"] || {}).transform_values do |v|
        v.sub(/<<now\+(\d+)s as HTTP-date>>/) { (now + Regexp.last_match(1).to_i).httpdate }
      end
      d = Tasalio::Transport.decide(c["endpoint"] || "/v1/batch", c["status"], headers, c["body"], now)
      assert_equal c["action"], d[:action].to_s
      assert_equal c["wait"], d[:wait] || "escalating" if c.key?("wait")
      assert_equal c["categories"], d[:categories] if c.key?("categories")
      assert_equal "disableGzip", d[:degrade].to_s.gsub(/_(\w)/) { Regexp.last_match(1).upcase } if c.key?("degrade")
      assert_equal c["billing"], d[:billing] if c.key?("billing")
    end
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

  cases("privacy").each do |c|
    define_method("test_privacy: #{c["name"]}") do
      got = case c["kind"]
            when "headers" then Tasalio::Normalize.headers(c["in"], c["sendDefaultPii"], Tasalio::Normalize::REDACTED + c.fetch("redactedKeys", []))
            when "path" then Tasalio::Normalize.path(c["in"])
            else Tasalio::Normalize.url(c["in"])
            end
      assert_equal c["out"], got
    end
  end

  def expand(value)
    value.sub(/\A<<(\d+) x( quoted)?>>\z/) { $2 ? JSON.generate("x" * $1.to_i) : "x" * $1.to_i }
  end

  def test_sampling
    self.class.cases("sampling").each { |c| assert_in_delta c["hash"], Tasalio::Normalize.fnv(c["unit"]), 1e-12, c["unit"] }
  end
end
