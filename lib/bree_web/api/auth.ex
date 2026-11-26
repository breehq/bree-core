defmodule BreeWeb.Api.Auth do
  @moduledoc "Function plugs for API controllers: scopes the caller's token must carry."
  import BreeWeb.Api.Errors

  @doc "Halts with 403 unless the token carries `scope` (`read`, `write` or `setup`)."
  def require_scope(conn, scope) do
    if scope in conn.assigns.auth.scopes do
      conn
    else
      send_error(
        conn,
        403,
        "insufficient_scope",
        "this needs the #{scope} scope; sign in again with: bree auth login --#{scope}"
      )
    end
  end
end
