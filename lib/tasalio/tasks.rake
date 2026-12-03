# frozen_string_literal: true

namespace :tasalio do
  desc "Send a test error, event, log and span to Tasalio and print what the server answered"
  task test: :environment do
    abort "Tasalio is not set up: run bin/rails g tasalio:install and set TASALIO_KEY" unless Tasalio.client

    exit(Tasalio.client.self_test ? 0 : 1)
  end
end
