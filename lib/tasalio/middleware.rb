# frozen_string_literal: true

module Tasalio
  # Rack middleware: a fresh scope per request (trace and identity from traceparent, baggage or the tsl_ cookies),
  # a SERVER span, and errors that escape the app. `use Tasalio::Middleware` in Sinatra or any Rack app.
  class Middleware
    def initialize(app, client = nil)
      @app = app
      @client = client
    end

    def call(env)
      client = @client || Tasalio.client
      return @app.call(env) unless client&.active?

      client.request(env) { @app.call(env) }
    end
  end
end
