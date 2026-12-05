defmodule Bree.Drain do
  @moduledoc """
  What a core node does before it stops (ADR 0028), so that work in progress
  goes on elsewhere. It's started last, so it's the first thing stopped, with
  everything else still running:

    1. the node's instance is marked draining: it's no longer ready for
       traffic, claims nothing, and is handed nothing;
    2. it waits for whatever routes traffic to stop sending it here
       (`endpoints_ms`);
    3. no more jobs are started here; those running finish as Oban stops;
    4. every agent's and Slack thread's server here is handed to another
       node, and builds running here are given up for another node to resume;
    5. requests held open to follow something end, on their next look at the
       instance, so their clients ask again elsewhere from where they were.

  What's left is released as the rest of the node stops. With no other node
  to hand anything to, nothing is handed: this node's coordinators run until
  they're stopped, and start again wherever the core next runs.
  """
  use GenServer
  require Logger
  alias Bree.{Claims, Instance}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, shutdown: config(:grace_ms)}

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    {:ok, nil}
  end

  @impl true
  def terminate(reason, _state) when reason == :shutdown or elem(reason, 0) == :shutdown do
    drain()
  catch
    kind, error -> Logger.error("draining failed: #{inspect({kind, error})}")
  end

  def terminate(_reason, _state), do: :ok

  @doc """
  Drains this node. Returns what became of its coordinators: how many were
  `handed` over running, started `cold` elsewhere, or `kept` for want of
  another node; the `builds` given up; and each handoff's gap in milliseconds.
  """
  def drain do
    Instance.drain()
    Logger.info("draining: waiting #{config(:endpoints_ms)} ms for traffic to move")
    Process.sleep(config(:endpoints_ms))
    pause_jobs()

    outcomes =
      (servers(Bree.Agents.ServerSupervisor, Bree.Agents.Server) ++
         servers(Bree.Slack.ThreadSupervisor, Bree.Slack.ThreadServer))
      |> Task.async_stream(
        fn {module, pid} -> hand_off(module, pid) end,
        max_concurrency: 20,
        timeout: 120_000,
        on_timeout: :kill_task
      )
      |> Enum.map(fn
        {:ok, outcome} -> outcome
        {:exit, _} -> :kept
      end)

    summary = %{
      handed: Enum.count(outcomes, &match?({:ok, _, _}, &1)),
      cold: Enum.count(outcomes, &match?({:cold, _}, &1)),
      kept: Enum.count(outcomes, &(&1 in [:none, :kept])),
      builds: give_up_builds(),
      gaps_ms: for({:ok, _node, gap} <- outcomes, do: gap)
    }

    # Requests following something look at the instance on their next tick.
    Process.sleep(Bree.recheck_ms())
    Logger.info("drained: #{inspect(summary)}")
    summary
  end

  defp servers(supervisor, module) do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(supervisor),
        is_pid(pid),
        do: {module, pid}
  catch
    :exit, _ -> []
  end

  defp hand_off(module, pid) do
    module.hand_off(pid)
  catch
    :exit, _ -> :kept
  end

  # A build's run can't be moved while it runs, but it can be resumed: it's
  # stopped here and its claim given up, and another node is told to look.
  defp give_up_builds do
    case Instance.successors() do
      [] ->
        0

      [successor | _] ->
        builds =
          for {build_id, org_id} <-
                Registry.select(Bree.Builds.Runs, [{{:"$1", :_, :"$2"}, [], [{{:"$1", :"$2"}}]}]) do
            Bree.Builds.Run.stop_here(build_id)
            Bree.Repo.with_org(org_id, fn -> Claims.abandon("build", build_id) end)
          end

        if builds != [], do: :erpc.cast(successor.node, Bree.Builds, :sweep, [0])
        length(builds)
    end
  end

  defp pause_jobs do
    Oban.pause_all_queues(Oban, local_only: true)
  catch
    _, _ -> :ok
  end

  defp config(key) do
    defaults = [endpoints_ms: 0, grace_ms: 20 * 60_000]
    Keyword.get(Application.get_env(:bree, __MODULE__, []), key, defaults[key])
  end
end
