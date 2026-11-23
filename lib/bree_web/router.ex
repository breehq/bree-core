defmodule BreeWeb.Router do
  use BreeWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :api_auth do
    plug BreeWeb.Plugs.ApiAuth
  end

  scope "/api/v0", BreeWeb.Api do
    pipe_through [:api, :api_auth]

    get "/conversations", ConversationController, :index
    post "/conversations", ConversationController, :create
    get "/conversations/:id", ConversationController, :show
    post "/conversations/:id/messages", ConversationController, :message
    get "/conversations/:id/events", ConversationController, :events

    get "/tasks/:id", TaskController, :show
    post "/tasks/:id/messages", TaskController, :message
    post "/tasks/:id/cancel", TaskController, :cancel
    get "/tasks/:id/events", TaskController, :events
  end
end
