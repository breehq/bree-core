defmodule BreeWeb.URLs do
  @moduledoc "The base URL people's browsers reach this server at: `:public_url` if set, else the request's own."
  import Plug.Conn

  def base(conn) do
    case Application.get_env(:bree, :public_url) do
      url when is_binary(url) and url != "" ->
        String.trim_trailing(url, "/")

      _ ->
        scheme =
          case get_req_header(conn, "x-forwarded-proto") do
            [proto | _] when proto in ["http", "https"] -> proto
            _ -> to_string(conn.scheme)
          end

        default_port = if scheme == "https", do: 443, else: 80
        forwarded? = get_req_header(conn, "x-forwarded-proto") != []
        port = if forwarded? or conn.port == default_port, do: "", else: ":#{conn.port}"
        "#{scheme}://#{conn.host}#{port}"
    end
  end
end
