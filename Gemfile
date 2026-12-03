# frozen_string_literal: true

source "https://rubygems.org"
gemspec

gem "minitest"
gem "rake"
gem "rack"
gem "opentelemetry-sdk"
rails = ENV.fetch("RAILS_VERSION", "8.1")
gem "rails", "~> #{rails}.0"
gem "sqlite3", ">= 1.4"
gem "sidekiq", ENV.fetch("SIDEKIQ_VERSION", ">= 7")
gem "sidekiq-cron", ENV.fetch("SIDEKIQ_CRON_VERSION", ">= 1.12")
gem "warden"
