defmodule BreeWeb.Plugs.ApiAuth do
  @moduledoc """
  Authenticates API requests with a user's access token from signing in
  (ADR 0011), and assigns `:auth` (`user`, `session`, `scopes`).
  """
  import Plug.Conn
  import BreeWeb.Api.Errors
  alias Bree.Auth.Sessions

  def init(opts), do: opts

  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         true <- Sessions.access_token?(token),
         {:ok, session, user} <- Sessions.authenticate(token) do
      assign(conn, :auth, %{user: user, session: session, scopes: session.scopes})
    else
      _ ->
        conn
        |> put_resp_header("www-authenticate", "Bearer")
        |> send_error(401, "unauthenticated", "sign in with: bree auth login")
    end
  end
end
