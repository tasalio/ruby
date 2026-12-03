# frozen_string_literal: true

source "https://rubygems.org"
gemspec

gem "minitest"
gem "rake"
gem "rack"
gem "opentelemetry-sdk"
rails = ENV.fetch("RAILS_VERSION", "8.1")
gem "rails", "~> #{rails}.0"
gem "sqlite3", rails == "7.2" ? "~> 1.4" : ">= 2.1"
gem "sidekiq"
gem "sidekiq-cron"
