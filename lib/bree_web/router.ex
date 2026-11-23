defmodule BreeWeb.Router do
  use BreeWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/api", BreeWeb do
    pipe_through :api
  end
end
