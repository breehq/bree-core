defmodule BreeWeb.Router do
  use BreeWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :mcp do
    plug BreeWeb.MCP.Auth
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

  scope "/mcp", BreeWeb do
    pipe_through :mcp
    post "/", MCPController, :post
  end

  scope "/mcp", BreeWeb do
    get "/", MCPController, :method_not_allowed
    delete "/", MCPController, :method_not_allowed
  end

  if Application.compile_env(:bree, :dev_routes) do
    scope "/poc", BreeWeb do
      get "/", PocController, :page
      get "/principals", PocController, :principals
      post "/token", PocController, :token
    end
  end
end
