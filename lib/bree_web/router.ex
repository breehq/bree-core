defmodule BreeWeb.Router do
  use BreeWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
    plug BreeWeb.Plugs.CLIVersion
  end

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :mcp do
    plug BreeWeb.MCP.Auth
  end

  pipeline :api_auth do
    plug BreeWeb.Plugs.ApiAuth
  end

  pipeline :user do
    plug BreeWeb.Plugs.RequireUser
  end

  pipeline :org do
    plug BreeWeb.Plugs.OrgScope
  end

  scope "/api/v0", BreeWeb.Api do
    pipe_through :api

    post "/auth/device", AuthController, :device
    post "/auth/token", AuthController, :token
    post "/auth/revoke", AuthController, :revoke
  end

  scope "/api/v0", BreeWeb.Api do
    pipe_through [:api, :api_auth, :user]

    get "/me", MeController, :show
    get "/me/invitations", MeController, :invitations
    post "/me/invitations/:id/accept", MeController, :accept_invitation
    get "/me/sessions", MeController, :sessions
    delete "/me/sessions/:id", MeController, :revoke_session

    get "/orgs", OrgController, :index
    post "/orgs", OrgController, :create
  end

  scope "/api/v0", BreeWeb.Api do
    pipe_through [:api, :api_auth, :org]

    get "/org", CurrentOrgController, :show
    post "/org/runtime/retry", CurrentOrgController, :retry
    get "/members", MemberController, :index
    get "/models", ModelController, :index
    put "/models/:provider", ModelController, :put
    delete "/models/:provider", ModelController, :delete
    get "/invitations", InvitationController, :index
    post "/invitations", InvitationController, :create
    delete "/invitations/:id", InvitationController, :delete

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

  scope "/internal/v0", BreeWeb.Internal do
    pipe_through :api
    post "/credentials", CredentialController, :fetch
  end

  scope "/mcp", BreeWeb do
    pipe_through :mcp
    post "/", MCPController, :post
  end

  scope "/mcp", BreeWeb do
    get "/", MCPController, :method_not_allowed
    delete "/", MCPController, :method_not_allowed
  end

  scope "/", BreeWeb do
    pipe_through :browser

    get "/device", DeviceController, :show
    post "/device", DeviceController, :lookup
    post "/device/approve", DeviceController, :approve
    post "/device/deny", DeviceController, :deny

    get "/signin", SignInController, :new
    get "/signin/done", SignInController, :done
    post "/signout", SignInController, :delete
    get "/auth/dev/form", SignInController, :dev_form
    get "/auth/:provider", SignInController, :start
    get "/auth/:provider/callback", SignInController, :callback
    post "/auth/:provider/callback", SignInController, :callback
  end

  if Application.compile_env(:bree, :dev_routes) do
    scope "/poc", BreeWeb do
      get "/", PocController, :page
      get "/principals", PocController, :principals
      post "/token", PocController, :token
    end
  end
end
