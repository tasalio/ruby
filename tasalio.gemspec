# frozen_string_literal: true

require_relative "lib/tasalio/version"

Gem::Specification.new do |s|
  s.name = "tasalio"
  s.version = Tasalio::VERSION
  s.summary = "Errors, events, logs, traces and heartbeats for Ruby and Rails, sent to Tasalio"
  s.description = "The Tasalio SDK for Ruby: a Railtie that hooks Rails.error, Rack middleware, ActiveJob, Solid Queue and Sidekiq, an OTLP logger and a small tracer. No dependencies beyond Ruby's own gems."
  s.authors = ["Tasalio"]
  s.homepage = "https://tasalio.com"
  s.license = "MIT"
  s.required_ruby_version = ">= 3.2"
  s.files = Dir["lib/**/*", "LICENSE", "README.md"]
  s.add_dependency "logger", "~> 1.4" # a bundled gem from Ruby 4.0
  s.metadata = {
    "rubygems_mfa_required" => "true",
    "source_code_uri" => "https://github.com/tasalio/ruby",
    "changelog_uri" => "https://github.com/tasalio/ruby/blob/main/CHANGELOG.md",
    "bug_tracker_uri" => "https://github.com/tasalio/ruby/issues",
    "documentation_uri" => "https://tasalio.com/docs/install/ruby",
  }
end
