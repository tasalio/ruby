# frozen_string_literal: true

require "bundler/gem_tasks"

# Each file in its own process: they install a global client and patch Net::HTTP in different ways.
task :test do
  Dir["test/*_test.rb"].sort.each { |f| ruby "-Itest", f }
end
task default: :test
