# frozen_string_literal: true

Rails.application.routes.draw do
  get "/orders/:id", to: "orders#show"
  get "/boom", to: "orders#boom"
  get "/up", to: proc { [200, {}, ["ok"]] }
end
