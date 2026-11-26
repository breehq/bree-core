defmodule BreeWeb.Plugs.ApiAuth do
  @moduledoc """
  Authenticates API requests and assigns `:auth` (`user`, `session`, `scopes`).
  A user's access token comes from signing in (ADR 0011). A principal's API
  token also assigns `:scope`, since it belongs to one organization.
  """
  import Plug.Conn
  import BreeWeb.Api.Errors
  alias Bree.Auth.{DeviceFlow, Sessions}

  def init(opts), do: opts

  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, auth, scope} <- authenticate(token) do
      conn = assign(conn, :auth, auth)
      if scope, do: assign(conn, :scope, scope), else: conn
    else
      _ ->
        conn
        |> put_resp_header("www-authenticate", "Bearer")
        |> send_error(401, "unauthenticated", "sign in with: bree auth login")
    end
  end

  defp authenticate(token) do
    with true <- Sessions.access_token?(token),
         {:ok, session, user} <- Sessions.authenticate(token) do
      {:ok, %{user: user, session: session, scopes: session.scopes}, nil}
    else
      _ -> principal_token(token)
    end
  end

  defp principal_token(token) do
    case Bree.Accounts.scope_for_token(token) do
      {:ok, scope} -> {:ok, %{user: nil, session: nil, scopes: DeviceFlow.scopes()}, scope}
      :error -> :error
    end
  end
end
