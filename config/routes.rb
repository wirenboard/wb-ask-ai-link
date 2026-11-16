# frozen_string_literal: true

WbAskAiLink::Engine.routes.draw do
  post "/events" => "events#create"
  post "/posts/:post_id/ask" => "posts#ask"
  post "/posts/:post_id/stop" => "posts#stop"
  post "/posts/:post_id/feedback" => "posts#feedback"
  get "/consent" => "consent#show"
  post "/consent" => "consent#create"
  delete "/consent" => "consent#destroy"
end

Discourse::Application.routes.draw { mount ::WbAskAiLink::Engine, at: "wb-ask-ai-link" }
