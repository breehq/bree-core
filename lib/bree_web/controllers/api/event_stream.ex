defmodule BreeWeb.Api.EventStream do
  @moduledoc """
  Streams an agent's events as NDJSON: those after `after`, then new ones as they
  arrive, until `wait` seconds pass (at most 60). Clients reconnect with the last
  `seq` they saw. An app's stream also ends at its token's expiry (`:until`)
  and once the token is revoked (`:alive?`).
  """
  import Plug.Conn
  alias Bree.Agents
  alias BreeWeb.Api.JSON

  @max_wait 60

  def stream(conn, agent_id, opts \\ []) do
    after_seq = int(conn.params["after"], 0)
    wait = min(int(conn.params["wait"], 0), @max_wait)
    wait_ms = min(wait * 1000, left(opts[:until]))
    alive? = opts[:alive?] || fn -> true end
    Agents.subscribe(agent_id)

    conn =
      conn
      |> put_resp_content_type("application/x-ndjson")
      |> send_chunked(200)

    {conn, cursor} = send_events(conn, Agents.list_events(agent_id, after_seq), after_seq)
    now = System.monotonic_time(:millisecond)
    loop(conn, {agent_id, alive?}, cursor, now + wait_ms, now + Bree.recheck_ms())
  end

  defp left(nil), do: @max_wait * 1000
  defp left(until), do: max(DateTime.diff(until, DateTime.utc_now(), :millisecond), 0)

  # Rechecks on a fixed schedule: other messages to this process don't postpone it.
  defp loop(conn, {_, alive?} = stream, cursor, deadline, recheck_at) do
    now = System.monotonic_time(:millisecond)

    # A draining node ends the stream: its client asks another from where it was.
    if now >= deadline or Bree.Instance.draining?() do
      conn
    else
      receive do
        {:event, seq, _run_id} when seq > cursor ->
          read(conn, stream, cursor, deadline)

        :app_token_revoked ->
          if alive?.(), do: loop(conn, stream, cursor, deadline, recheck_at), else: conn

        _other ->
          loop(conn, stream, cursor, deadline, recheck_at)
      after
        max(min(deadline, recheck_at) - now, 0) -> read(conn, stream, cursor, deadline)
      end
    end
  end

  defp read(conn, {agent_id, alive?} = stream, cursor, deadline) do
    if alive?.() do
      {conn, cursor} = send_events(conn, Agents.list_events(agent_id, cursor), cursor)

      loop(
        conn,
        stream,
        cursor,
        deadline,
        System.monotonic_time(:millisecond) + Bree.recheck_ms()
      )
    else
      conn
    end
  end

  defp send_events(conn, events, cursor) do
    withdrawn = Bree.Profiles.withdrawn_runs(Enum.map(events, & &1.run_id))

    Enum.reduce_while(events, {conn, cursor}, fn e, {conn, _} ->
      case chunk(conn, Jason.encode!(marked(e, withdrawn)) <> "\n") do
        {:ok, conn} -> {:cont, {conn, e.seq}}
        {:error, _closed} -> {:halt, {conn, cursor}}
      end
    end)
  end

  defp marked(event, withdrawn) do
    if MapSet.member?(withdrawn, event.run_id),
      do: event |> JSON.render() |> Map.put(:withdrawn, true),
      else: JSON.render(event)
  end

  defp int(nil, default), do: default

  defp int(value, default) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> n
      _ -> default
    end
  end
end
