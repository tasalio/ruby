# frozen_string_literal: true

require_relative "helper"
require_relative "fixture_runner"

# Every spec fixture case for this SDK's capabilities. Only a case for something Ruby does not have is skipped, with
# its reason in tasalio-spec.json: a case that ends its process, or needs one with frozen globals, runs in a child.
class FixturesTest < Minitest::Test
  SKIPPED = FixtureRunner::MANIFEST["skipped"]

  FixtureRunner.load_cases.each do |file, kase|
    define_method("test_#{file}: #{kase["name"]}") do
      skip SKIPPED[kase["name"]] if SKIPPED.key?(kase["name"])
      runner = FixtureRunner::Runner.new(self, file, kase)
      case FixtureRunner.child_mode(kase)
      when "process" then runner.run_in_child
      when "frozen"
        child = [RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), File.expand_path("fixture_child.rb", __dir__)]
        out, status = Open3.capture2e(*child, "frozen", file, kase["name"])
        assert status.success?, out
      else runner.run
      end
    end
  end

  def test_only_cases_for_what_ruby_lacks_are_skipped
    assert_equal ["a framework proxy is sent as its type name", "key: Django's sensitive_post_parameters are words of the key list",
                  "key: Laravel's dontFlash is an exact name", "key: Laravel's dontFlash matches no other key",
                  "key: Symfony's password_parameter is an exact name"], SKIPPED.keys.sort
    assert_operator FixtureRunner.load_cases.size, :>=, 150
  end
end
