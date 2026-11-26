defmodule BreeWeb.Plugs.RequireUser do
  @moduledoc "Halts unless the caller signed in as a user: these routes are about a person, not an organization."
  import BreeWeb.Api.Errors

  def init(opts), do: opts

  def call(%{assigns: %{auth: %{user: user}}} = conn, _opts) when user != nil, do: conn

  def call(conn, _opts),
    do: send_error(conn, 403, "user_required", "this needs a person's sign-in: bree auth login")
end
