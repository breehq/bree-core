defmodule BreeWeb.Health do
  @moduledoc """
  Probes for whatever runs the core. `/livez` answers while the node serves
  HTTP. `/readyz` answers 200 while the node should be sent traffic: it has
  seen the database enforce organization isolation, and it isn't draining
  (ADR 0028); otherwise 503. A node that can't reach the database stays
  ready: it answers 503 at once, which a client retries.

  Every other request is refused with 503 until the database has been seen
  to enforce organization isolation.
  """
  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{path_info: ["livez"]} = conn, _opts), do: answer(conn, 200, "live")

  def call(%Plug.Conn{path_info: ["readyz"]} = conn, _opts) do
    if Bree.Owning.verified?() and not Bree.Instance.draining?(),
      do: answer(conn, 200, "ready"),
      else: answer(conn, 503, "not ready")
  end

  def call(conn, _opts) do
    if Bree.Owning.verified?(), do: conn, else: answer(conn, 503, "starting")
  end

  defp answer(conn, status, body) do
    conn |> put_resp_content_type("text/plain") |> send_resp(status, body) |> halt()
  end
end
