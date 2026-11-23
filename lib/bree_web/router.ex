defmodule BreeWeb.Router do
  use BreeWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :mcp do
    plug BreeWeb.MCP.Auth
  end

  scope "/api", BreeWeb do
    pipe_through :api
  end

  scope "/mcp", BreeWeb do
    pipe_through :mcp
    post "/", MCPController, :post
  end

  scope "/mcp", BreeWeb do
    get "/", MCPController, :method_not_allowed
    delete "/", MCPController, :method_not_allowed
  end
end
