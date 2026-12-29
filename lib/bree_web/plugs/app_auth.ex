defmodule BreeWeb.Plugs.AppAuth do
  @moduledoc """
  Authenticates requests under `/api/v0/app` with an app's access token
  (ADR 0039), and assigns `:app_auth` (`token`, `app`, `org`, `principal`).
  """
  import Plug.Conn
  import BreeWeb.Api.Errors
  alias Bree.Apps.Tokens

  def init(opts), do: opts

  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         true <- Tokens.app_token?(token),
         {:ok, auth} <- Tokens.authenticate(token) do
      assign(conn, :app_auth, auth)
    else
      _ -> unauthenticated(conn)
    end
  end

  @doc "Answers 401: the app has to exchange a new assertion."
  def unauthenticated(conn) do
    conn
    |> put_resp_header("www-authenticate", "Bearer")
    |> send_error(401, "unauthenticated", "exchange a new assertion at /api/v0/apps/token")
  end
end
