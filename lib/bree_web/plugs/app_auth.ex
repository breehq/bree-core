defmodule BreeWeb.Plugs.AppAuth do
  @moduledoc false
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
      _ ->
        conn
        |> put_resp_header("www-authenticate", "Bearer")
        |> send_error(401, "unauthenticated", "exchange a new assertion at /api/v0/apps/token")
    end
  end
end
