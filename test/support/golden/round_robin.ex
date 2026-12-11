defmodule Bree.Golden.RoundRobin do
  @moduledoc """
  A reverse proxy that sends each request to the next of several core nodes,
  so a worker's calls and agents' tool calls land on every node, as they
  would behind a Kubernetes service.
  """
  @behaviour Plug
  import Plug.Conn

  def start(upstreams) do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    {:ok, server} =
      Bandit.start_link(
        plug: {__MODULE__, {counter, upstreams}},
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, {counter, upstreams}) do
    n = Agent.get_and_update(counter, &{&1, &1 + 1})
    upstream = Enum.at(upstreams, rem(n, length(upstreams)))
    {:ok, body, conn} = read_body(conn, length: 10_000_000)

    headers =
      for {k, v} <- conn.req_headers,
          k not in ["host", "content-length", "connection"],
          do: {k, v}

    resp =
      Req.request!(
        method: conn.method |> String.downcase() |> String.to_existing_atom(),
        url:
          upstream <>
            conn.request_path <>
            if(conn.query_string == "", do: "", else: "?" <> conn.query_string),
        headers: headers,
        body: body,
        retry: false,
        decode_body: false,
        receive_timeout: 120_000
      )

    conn =
      Enum.reduce(resp.headers, conn, fn {k, vs}, c ->
        if k in ["transfer-encoding", "content-length", "connection"],
          do: c,
          else: put_resp_header(c, k, Enum.join(List.wrap(vs), ","))
      end)

    send_resp(conn, resp.status, resp.body)
  end
end
