defmodule Bree.Instance do
  @moduledoc """
  This core node's incarnation (ADR 0028): a row in `core_instances` with an
  id that's new at every boot, kept live by a heartbeat. Coordinators' claims
  name it, and are anyone's to take once its heartbeat is older than the
  lease.

  A node that hasn't managed a heartbeat for most of the lease, by its own
  clock, or that finds its row lapsed, stops this process, and with it
  everything started after it: what it owned may be owned elsewhere by now.
  It starts again as a new incarnation.

  The heartbeat has a connection of its own, so a busy pool can't starve it.
  """
  use GenServer
  require Logger

  @doc "This node's instance id."
  def id, do: :persistent_term.get(__MODULE__)

  @doc "How long after its last heartbeat an instance counts as live, in seconds."
  def lease_s, do: config(:lease_ms) / 1000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  def child_spec(opts),
    do: %{id: opts[:name] || __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, conn} = connect()
    id = UUIDv7.generate()

    Postgrex.query!(
      conn,
      """
      INSERT INTO core_instances (id, node, version, started_at, heartbeat_at)
      VALUES ($1, $2, $3, now(), now())
      """,
      [Ecto.UUID.dump!(id), Atom.to_string(node()), version()]
    )

    Postgrex.query!(
      conn,
      "DELETE FROM core_instances WHERE heartbeat_at < now() - interval '1 day'",
      []
    )

    # Only the node's own instance is the one claims are made for.
    unless opts[:name], do: :persistent_term.put(__MODULE__, id)
    Logger.info("core instance started", instance: id)
    Process.send_after(self(), :beat, config(:heartbeat_ms))
    {:ok, %{id: id, conn: conn, beat_at: now_ms()}}
  end

  @impl true
  def handle_info(:beat, state) do
    sent = now_ms()

    cond do
      sent - state.beat_at > config(:lease_ms) - config(:heartbeat_ms) ->
        expired(state, "no heartbeat for #{sent - state.beat_at} ms")

      true ->
        case beat(state) do
          {:ok, 1} ->
            Process.send_after(self(), :beat, config(:heartbeat_ms))
            {:noreply, %{state | beat_at: sent}}

          {:ok, 0} ->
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
    Postgrex.query(state.conn, "DELETE FROM core_instances WHERE id = $1", [
      Ecto.UUID.dump!(state.id)
    ])
  catch
    _, _ -> :ok
  end

  defp beat(state) do
    case Postgrex.query(
           state.conn,
           """
           UPDATE core_instances SET heartbeat_at = now(), node = $3
           WHERE id = $1 AND heartbeat_at > now() - make_interval(secs => $2)
           """,
           [Ecto.UUID.dump!(state.id), lease_s(), Atom.to_string(node())],
           timeout: max(config(:heartbeat_ms), 1_000)
         ) do
      {:ok, %{num_rows: n}} -> {:ok, n}
      {:error, e} -> {:error, e}
    end
  catch
    :exit, reason -> {:error, %RuntimeError{message: inspect(reason)}}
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
    |> Keyword.take(
      ~w(hostname port socket_dir username password database ssl ssl_opts parameters)a
    )
    |> Keyword.merge(pool_size: 1, socket_options: [keepalive: true])
    |> Postgrex.start_link()
  end

  defp version, do: to_string(Application.spec(:bree, :vsn))
  defp now_ms, do: System.monotonic_time(:millisecond)

  defp config(key) do
    defaults = [heartbeat_ms: 5_000, lease_ms: 15_000]
    Keyword.get(Application.get_env(:bree, __MODULE__, []), key, defaults[key])
  end
end
