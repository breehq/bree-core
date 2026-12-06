defmodule Bree.Instance do
  @moduledoc """
  This core node's incarnation (ADR 0028): a row in `core_instances` with an
  id that's new at every boot, kept live by a heartbeat. Coordinators' claims
  name it, and are anyone's to take once its heartbeat is older than the
  lease.

  A node that hasn't managed a heartbeat for most of the lease, by its own
  clock, or that finds its row lapsed, stops this process, and with it
  everything started after it: what it owned may be owned elsewhere by now.
  It starts again as a new incarnation, once the database answers
  (`Bree.Owning`). Until one has started, the node has no instance, and
  claims nothing.

  The heartbeat has a connection of its own, so a busy pool can't starve it.

  Each heartbeat also says which Postgres server answered it, by when the
  server started. When that changes, the database failed over or restarted,
  and may have lost the last commits it acknowledged: what this node's
  coordinators remember can be ahead of it. The instance stops, so that they
  start again from the database, and first moves the epoch sequence far
  ahead, so that no epoch is given out twice.

  A node that's about to stop marks its instance draining (`drain/1`): it
  isn't ready for traffic, claims nothing more, and isn't handed anything.
  """
  use GenServer
  require Logger

  @none "00000000-0000-0000-0000-000000000000"

  @doc "This node's instance id: its last incarnation's, or one no instance has before the first."
  def id, do: :persistent_term.get(__MODULE__, @none)

  @doc "Whether this node has an instance running: only then does it own anything."
  def live?, do: Process.whereis(__MODULE__) != nil

  @doc "How long after its last heartbeat an instance counts as live, in seconds."
  def lease_s, do: config(:lease_ms) / 1000

  @doc "Whether this node's instance is draining."
  def draining?, do: :persistent_term.get({__MODULE__, :draining}, false)

  @doc "Marks the node draining, for good: its instance, and any it starts later."
  def drain do
    :persistent_term.put({__MODULE__, :draining}, true)
    drain(__MODULE__)
  catch
    :exit, _ -> :ok
  end

  @doc false
  def drain(server), do: GenServer.call(server, :drain)

  @doc """
  The live instances a coordinator can be handed to, the newest version first:
  `%{id, node, version}`. Never this one, nor one that's draining.
  """
  def successors do
    __MODULE__
    |> GenServer.call(:successors)
    |> Enum.map(fn [id, node, version] ->
      %{id: Ecto.UUID.load!(id), node: String.to_atom(node), version: version}
    end)
    |> Enum.sort_by(&parse(&1.version), {:desc, Version})
  end

  defp parse(version) do
    case Version.parse(version) do
      {:ok, version} -> version
      :error -> %Version{major: 0, minor: 0, patch: 0}
    end
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)
  end

  def child_spec(opts),
    do: %{id: opts[:name] || __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, conn} = connect()
    id = UUIDv7.generate()
    own? = opts[:name] == nil

    with {:ok, %{rows: [[server]]}} <-
           query(
             conn,
             """
             INSERT INTO core_instances (id, node, version, started_at, heartbeat_at, draining)
             VALUES ($1, $2, $3, now(), now(), $4)
             RETURNING pg_postmaster_start_time()
             """,
             [Ecto.UUID.dump!(id), Atom.to_string(node()), version(), own? and draining?()]
           ),
         {:ok, _} <-
           query(
             conn,
             "DELETE FROM core_instances WHERE heartbeat_at < now() - interval '1 day'",
             []
           ) do
      # Only the node's own instance is the one claims are made for.
      if own?, do: :persistent_term.put(__MODULE__, id)
      Logger.info("core instance started", instance: id)
      Process.send_after(self(), :beat, config(:heartbeat_ms))
      {:ok, %{id: id, conn: conn, beat_at: now_ms(), own?: own?, server: server}}
    else
      {:error, e} ->
        GenServer.stop(conn)
        {:stop, {:shutdown, e}}
    end
  end

  @impl true
  def handle_call(:successors, _from, state) do
    %{rows: rows} =
      Postgrex.query!(
        state.conn,
        """
        SELECT id, node, version FROM core_instances
        WHERE id <> $1 AND NOT draining AND heartbeat_at > now() - make_interval(secs => $2)
        ORDER BY started_at DESC
        """,
        [Ecto.UUID.dump!(state.id), lease_s()]
      )

    {:reply, rows, state}
  end

  def handle_call(:drain, _from, state) do
    case query(state.conn, "UPDATE core_instances SET draining = true WHERE id = $1", [
           Ecto.UUID.dump!(state.id)
         ]) do
      {:ok, _} -> Logger.info("core instance draining", instance: state.id)
      {:error, e} -> Logger.error("marking the instance draining failed: #{Exception.message(e)}")
    end

    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:beat, state) do
    sent = now_ms()

    cond do
      sent - state.beat_at > config(:lease_ms) - config(:heartbeat_ms) ->
        expired(state, "no heartbeat for #{sent - state.beat_at} ms")

      true ->
        case beat(state) do
          {:ok, _, server} when server != state.server ->
            failed_over(state, server)

          {:ok, 1, _} ->
            Process.send_after(self(), :beat, config(:heartbeat_ms))
            {:noreply, %{state | beat_at: sent}}

          {:ok, 0, _} ->
            expired(state, "its heartbeat lapsed")

          {:error, e} ->
            Logger.warning("the instance's heartbeat failed: #{Exception.message(e)}")
            Process.send_after(self(), :beat, div(config(:heartbeat_ms), 5))
            {:noreply, state}
        end
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    query(state.conn, "DELETE FROM core_instances WHERE id = $1", [Ecto.UUID.dump!(state.id)])
  end

  defp beat(state) do
    with {:ok, %{rows: [[n, server]]}} <-
           query(
             state.conn,
             """
             WITH beat AS (
               UPDATE core_instances SET heartbeat_at = now(), node = $3
               WHERE id = $1 AND heartbeat_at > now() - make_interval(secs => $2)
               RETURNING 1
             )
             SELECT (SELECT count(*) FROM beat), pg_postmaster_start_time()
             """,
             [Ecto.UUID.dump!(state.id), lease_s(), Atom.to_string(node())]
           ),
         do: {:ok, n, server}
  end

  defp query(conn, sql, params) do
    Postgrex.query(conn, sql, params, timeout: max(config(:heartbeat_ms), 1_000))
  catch
    :exit, reason -> {:error, %RuntimeError{message: inspect(reason)}}
  end

  # More epochs than a failover could have lost.
  @epochs_ahead 1_000_000

  defp failed_over(state, server) do
    Logger.error(
      "Postgres failed over or restarted (the server answering started at #{server}, not #{state.server}); commits it acknowledged may be lost, so this core instance stops, and what it owned starts again from the database",
      instance: state.id
    )

    case query(
           state.conn,
           "SELECT setval('coordinator_epochs', last_value + $1) FROM coordinator_epochs",
           [@epochs_ahead]
         ) do
      {:ok, %{rows: [[epoch]]}} ->
        Logger.error("coordinator epochs go on from #{epoch}")

      {:error, e} ->
        Logger.error("moving coordinator epochs ahead failed: #{Exception.message(e)}")
    end

    {:stop, {:shutdown, :failed_over}, state}
  end

  defp expired(state, why) do
    Logger.error(
      "this core instance is no longer live (#{why}); stopping what it owned",
      instance: state.id
    )

    {:stop, {:shutdown, :expired}, state}
  end

  defp connect do
    Bree.Repo.Postgres.config()
    |> Keyword.take(~w(hostname port socket_dir username password database ssl ssl_opts parameters
        backoff_min backoff_max)a)
    # A heartbeat that can't be sent fails soon, not when the lease is nearly over.
    |> Keyword.merge(
      pool_size: 1,
      socket_options: [keepalive: true],
      queue_target: 250,
      queue_interval: 250
    )
    |> Postgrex.start_link()
  end

  defp version, do: to_string(Application.spec(:bree, :vsn))
  defp now_ms, do: System.monotonic_time(:millisecond)

  defp config(key) do
    defaults = [heartbeat_ms: 5_000, lease_ms: 15_000]
    Keyword.get(Application.get_env(:bree, __MODULE__, []), key, defaults[key])
  end
end
