defmodule BreeWeb.Api.Errors do
  @moduledoc "API errors: a stable `error` code and a message that says how to fix it."
  import Plug.Conn

  def send_error(conn, status, code, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: code, message: message}))
    |> halt()
  end
end
