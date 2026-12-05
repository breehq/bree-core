defmodule BreeWeb.Health do
  @moduledoc """
  Probes for whatever runs the core. `/livez` answers while the node serves
  HTTP. `/readyz` answers 200 while the node should be sent traffic: its
  instance is live and not draining (ADR 0028); otherwise 503.
  """
  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{path_info: ["livez"]} = conn, _opts), do: answer(conn, 200, "live")

  def call(%Plug.Conn{path_info: ["readyz"]} = conn, _opts) do
    if Bree.Instance.ready?(),
      do: answer(conn, 200, "ready"),
      else: answer(conn, 503, "not ready")
  end

  def call(conn, _opts), do: conn

  defp answer(conn, status, body) do
    conn |> put_resp_content_type("text/plain") |> send_resp(status, body) |> halt()
  end
end
