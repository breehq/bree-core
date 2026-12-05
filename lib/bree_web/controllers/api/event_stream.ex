defmodule BreeWeb.Api.EventStream do
  @moduledoc """
  Streams an agent's events as NDJSON: those after `after`, then new ones as they
  arrive, until `wait` seconds pass (at most 60). Clients reconnect with the last
  `seq` they saw.
  """
  import Plug.Conn
  alias Bree.Agents
  alias BreeWeb.Api.JSON

  @max_wait 60

  def stream(conn, agent_id) do
    after_seq = int(conn.params["after"], 0)
    wait = min(int(conn.params["wait"], 0), @max_wait)
    Agents.subscribe(agent_id)

    conn =
      conn
      |> put_resp_content_type("application/x-ndjson")
      |> send_chunked(200)

    {conn, cursor} = send_events(conn, Agents.list_events(agent_id, after_seq), after_seq)
    deadline = System.monotonic_time(:millisecond) + wait * 1000
    loop(conn, agent_id, cursor, deadline)
  end

  defp loop(conn, agent_id, cursor, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    # A draining node ends the stream: its client asks another from where it was.
    if remaining <= 0 or Bree.Instance.draining?() do
      conn
    else
      read? =
        receive do
          {:event, seq, _run_id} when seq > cursor -> true
          _other -> false
        after
          min(remaining, Bree.recheck_ms()) -> true
        end

      {conn, cursor} =
        if read?,
          do: send_events(conn, Agents.list_events(agent_id, cursor), cursor),
          else: {conn, cursor}

      loop(conn, agent_id, cursor, deadline)
    end
  end

  defp send_events(conn, events, cursor) do
    Enum.reduce_while(events, {conn, cursor}, fn e, {conn, _} ->
      case chunk(conn, Jason.encode!(JSON.render(e)) <> "\n") do
        {:ok, conn} -> {:cont, {conn, e.seq}}
        {:error, _closed} -> {:halt, {conn, cursor}}
      end
    end)
  end

  defp int(nil, default), do: default

  defp int(value, default) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> n
      _ -> default
    end
  end
end
