# frozen_string_literal: true

source "https://rubygems.org"
gemspec

gem "minitest"
gem "rake"
gem "rack"
gem "opentelemetry-sdk"
rails = ENV["RAILS_VERSION"].to_s.empty? ? "8.1" : ENV["RAILS_VERSION"]
gem "rails", "~> #{rails}.0"
gem "sqlite3", ">= 1.4"
gem "sidekiq", ENV["SIDEKIQ_VERSION"].to_s.empty? ? ">= 7" : ENV["SIDEKIQ_VERSION"]
gem "sidekiq-cron", ENV["SIDEKIQ_CRON_VERSION"].to_s.empty? ? ">= 1.12" : ENV["SIDEKIQ_CRON_VERSION"]
gem "warden"
gem "tzinfo-data", platforms: %i[windows jruby]
gem "resque"
