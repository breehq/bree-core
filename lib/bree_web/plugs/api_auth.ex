defmodule BreeWeb.Plugs.ApiAuth do
  @moduledoc "Authenticates API requests by bearer token and assigns `:scope`."
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, scope} <- Bree.Accounts.scope_for_token(token) do
      assign(conn, :scope, scope)
    else
      _ ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(401, ~s({"error":"unauthorized"}))
        |> halt()
    end
  end
end
