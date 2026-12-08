defmodule Bree.Activity.Watcher do
  @moduledoc """
  Follows an organization's sandboxes on Substrate while someone on this node
  follows its activity: lists its actors every `poll_ms`, and publishes each
  change of state, with how long the one before it lasted, to this node's
  followers. It stops a little after the last follower leaves.
  """
  use GenServer, restart: :transient
  require Logger
  alias Bree.{Activity, Repo, Substrate}
  alias Bree.Accounts.Organization

  @registry Bree.Activity.Registry
  @supervisor Bree.Activity.Watchers
  @linger_ms 5_000
  @workers_every_ms 10_000

  def watch(org_id, pid) do
    case start(org_id) do
      {:ok, watcher} -> GenServer.cast(watcher, {:watch, pid})
      _ -> :ok
    end

    :ok
  end

  @doc "The organization's actors as last seen: name => %{state, worker, since}."
  def actors(%Organization{} = org) do
    case whereis(org.id) do
      nil -> list(org)
      pid -> GenServer.call(pid, :actors)
    end
  end

  @doc "The workers sandboxes run on."
  def workers(%Organization{} = org) do
    case whereis(org.id) do
      nil -> list_workers()
      pid -> GenServer.call(pid, :workers)
    end
  end

  defp whereis(org_id) do
    case Registry.lookup(@registry, org_id) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  defp start(org_id) do
    case whereis(org_id) do
      nil ->
        case DynamicSupervisor.start_child(@supervisor, {__MODULE__, org_id}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          other -> other
        end

      pid ->
        {:ok, pid}
    end
  end

  def start_link(org_id),
    do: GenServer.start_link(__MODULE__, org_id, name: {:via, Registry, {@registry, org_id}})

  @impl true
  def init(org_id) do
    org = Repo.system(fn -> Repo.get!(Organization, org_id) end)
    send(self(), :poll)
    send(self(), :workers)
    {:ok, %{org: org, watchers: MapSet.new(), actors: list(org), workers: [], linger: nil}}
  end

  @impl true
  def handle_cast({:watch, pid}, state) do
    Process.monitor(pid)
    if state.linger, do: Process.cancel_timer(state.linger)
    {:noreply, %{state | watchers: MapSet.put(state.watchers, pid), linger: nil}}
  end

  @impl true
  def handle_call(:actors, _from, state), do: {:reply, state.actors, state}
  def handle_call(:workers, _from, state), do: {:reply, state.workers, state}

  @impl true
  def handle_info(:poll, state) do
    Process.send_after(self(), :poll, poll_ms())
    {:noreply, %{state | actors: diff(state.org, state.actors, list(state.org))}}
  end

  def handle_info(:workers, state) do
    Process.send_after(self(), :workers, @workers_every_ms)
    workers = list_workers()

    if workers != state.workers,
      do: Activity.publish_local(state.org.id, "workers", %{workers: workers})

    {:noreply, %{state | workers: workers}}
  end

  def handle_info({:DOWN, _ref, :process, pid, _}, state) do
    watchers = MapSet.delete(state.watchers, pid)

    linger =
      if MapSet.size(watchers) == 0, do: Process.send_after(self(), :linger, @linger_ms)

    {:noreply, %{state | watchers: watchers, linger: linger}}
  end

  def handle_info(:linger, %{watchers: watchers} = state) do
    if MapSet.size(watchers) == 0, do: {:stop, :normal, state}, else: {:noreply, state}
  end

  # A failed listing keeps what was last seen.
  defp list(org) do
    case Substrate.list_actors(org.atespace) do
      {:ok, actors} ->
        now = System.system_time(:millisecond)

        Map.new(actors, fn a ->
          {a.name, %{state: a.state, worker: a.worker, since: a.updated_ms || now}}
        end)

      {:error, e} ->
        Logger.warning("listing #{org.atespace}'s actors failed: #{inspect(e)}")
        nil
    end
  end

  defp list_workers do
    case Substrate.list_workers() do
      {:ok, workers} -> Enum.sort_by(workers, & &1.name)
      {:error, _} -> []
    end
  end

  defp diff(_org, old, nil), do: old

  defp diff(org, old, new) do
    old = old || %{}

    Map.new(new, fn {name, now} ->
      case old[name] do
        %{state: s, worker: w} = before when s == now.state and w == now.worker ->
          {name, before}

        before ->
          Activity.publish_local(org.id, "actor", %{
            actor: name,
            state: now.state,
            previous: before && before.state,
            worker: now.worker,
            previous_ms: before && now.since - before.since
          })

          {name, now}
      end
    end)
    |> tap(fn current ->
      for {name, before} <- old, not Map.has_key?(current, name) do
        Activity.publish_local(org.id, "actor", %{
          actor: name,
          state: :deleted,
          previous: before.state,
          worker: nil,
          previous_ms: nil
        })
      end
    end)
  end

  defp poll_ms, do: Application.get_env(:bree, __MODULE__, [])[:poll_ms] || 150
end
