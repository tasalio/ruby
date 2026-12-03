# frozen_string_literal: true

require "sinatra/base"
require "tasalio"

Tasalio.init(service: "e2e-sinatra")

class App < Sinatra::Base
  use Tasalio::Middleware

  get "/hello/:name" do
    Tasalio.track("greeted", name: params[:name])
    Tasalio.logger.info("hello #{params[:name]}")
    Tasalio.monitor("tok-sinatra") { "the nightly task" }
    "hi #{params[:name]}"
  end

  get "/boom" do
    raise "sinatra boom"
  end
end

run App
