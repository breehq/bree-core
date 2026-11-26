defmodule BreeWeb.Plugs.CLIVersion do
  @moduledoc "Tells the CLI which of its versions this server supports, and the latest it knows of."
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    config = Application.get_env(:bree, __MODULE__, [])

    conn
    |> put_resp_header("bree-cli-minimum-version", config[:minimum] || "0.0.0")
    |> then(fn c ->
      if latest = config[:latest],
        do: put_resp_header(c, "bree-cli-latest-version", latest),
        else: c
    end)
  end
end
