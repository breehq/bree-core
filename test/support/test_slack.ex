defmodule Bree.TestSlack do
  @moduledoc """
  Slack's Web API over HTTP, for tests with more than one node: every node's
  calls come here, are kept in order, and are answered. `start/0` returns the
  URL to give `Bree.Slack.API`.
  """
  @behaviour Plug
  import Plug.Conn

  def start do
    {:ok, _} = Agent.start_link(fn -> [] end, name: __MODULE__)

    {:ok, server} =
      Bandit.start_link(plug: __MODULE__, port: 0, ip: {127, 0, 0, 1}, startup_log: false)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}/"
  end

  @doc "The calls made so far, `{method, params}`, oldest first."
  def calls, do: Agent.get(__MODULE__, & &1)

  def calls(method), do: for({^method, params} <- calls(), do: params)

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    method = List.last(conn.path_info)
    {:ok, body, conn} = read_body(conn)
    Agent.update(__MODULE__, &(&1 ++ [{method, URI.decode_query(body)}]))

    answer =
      case method do
        "oauth.v2.access" ->
          %{
            ok: true,
            access_token: "xoxb-1",
            refresh_token: "xoxe-1",
            expires_in: 43_200,
            bot_user_id: "UBREE",
            app_id: "A1",
            team: %{id: "T0CLUSTER", name: "Cluster Slack"},
            is_enterprise_install: false
          }

        "users.info" ->
          %{ok: true, user: %{name: "someone", profile: %{display_name: "Ada L"}}}

        m when m in ["chat.postMessage", "chat.startStream"] ->
          %{ok: true, ts: "999.#{System.unique_integer([:positive])}"}

        "conversations.replies" ->
          %{ok: true, messages: []}

        _ ->
          %{ok: true}
      end

    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(answer))
  end
end
