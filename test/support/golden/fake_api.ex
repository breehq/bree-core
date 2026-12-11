defmodule Bree.Golden.FakeAPI do
  @moduledoc """
  Another company system for golden tests: an HTTP server that records every
  request with its headers and answers from a function the test sets.
  Extensions reach it through the core's `http.request`, the host mapped to
  it by the `upstreams` setting.
  """
  @behaviour Plug
  import Plug.Conn

  def start(name) do
    {:ok, _} =
      Agent.start_link(fn -> %{calls: [], answer: fn _ -> {200, %{ok: true}} end} end, name: name)

    {:ok, server} =
      Bandit.start_link(plug: {__MODULE__, name}, port: 0, ip: {127, 0, 0, 1}, startup_log: false)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end

  @doc "Every request so far: `%{method, path, headers, body}`, oldest first."
  def calls(name), do: Agent.get(name, & &1.calls)

  @doc "Answers requests with `fun.(request)`, which returns `{status, body}`."
  def answer(name, fun), do: Agent.update(name, &%{&1 | answer: fun})

  @impl true
  def init(name), do: name

  @impl true
  def call(conn, name) do
    {:ok, raw, conn} = read_body(conn)

    body =
      case Jason.decode(raw) do
        {:ok, b} -> b
        _ -> raw
      end

    request = %{
      method: conn.method,
      path: conn.request_path,
      headers: Map.new(conn.req_headers),
      body: body
    }

    Agent.update(name, &%{&1 | calls: &1.calls ++ [request]})
    {status, answer} = Agent.get(name, & &1.answer).(request)

    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(answer))
  end
end
