# frozen_string_literal: true

# One fixture case in a process of its own (see FixtureRunner.child_mode). Not a test file: fixtures_test.rb runs it.
#   frozen <file> <case>          every global the SDK patches is frozen before it starts
#   process <file> <case> <url>   the steps end the process: a signal, or an uncaught error
mode, file, name, url = ARGV
require "net/http"
Net::HTTP.freeze if mode == "frozen"
require_relative "fixture_runner"

kase = FixtureRunner.find(file, name) or abort("no case #{name}")
test = Class.new { include Minitest::Assertions; attr_accessor :assertions }.new
test.assertions = 0
runner = FixtureRunner::Runner.new(test, file, kase)
if mode == "frozen"
  runner.run
  abort "Net::HTTP was patched" if Net::HTTP.ancestors.include?(Tasalio::NetHTTP)
  abort "the skipped integration was not logged" unless runner.logged?("warn", "net_http")
else
  runner.run_as_child(url)
end
