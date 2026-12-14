defmodule Bree.Activity.WatcherTest do
  use Bree.DataCase, async: false

  import Mox
  alias Bree.{Activity, Fixtures}
  alias Bree.Substrate.Actor

  setup :set_mox_global

  setup do
    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Bree.Activity.Watchers),
          do: DynamicSupervisor.terminate_child(Bree.Activity.Watchers, pid)
    end)
  end

  setup do
    {:ok, org} = Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})
    stub(Bree.SubstrateMock, :list_workers, fn -> {:ok, [%{name: "w1", pool: "p"}]} end)
    %{org: org}
  end

  defp states(test, list), do: Agent.update(test, fn _ -> list end)

  test "each change of a sandbox's state is published, with how long the one before lasted", %{
    org: org
  } do
    {:ok, seq} = Agent.start_link(fn -> [] end)
    on_exit(fn -> if Process.alive?(seq), do: Agent.stop(seq) end)

    stub(Bree.SubstrateMock, :list_actors, fn "acme" ->
      {:ok, Agent.get(seq, & &1)}
    end)

    states(seq, [%Actor{name: "f-1", state: :suspended, updated_ms: 1_000}])
    Activity.subscribe(org.id)

    states(seq, [%Actor{name: "f-1", state: :resuming, worker: "w1", updated_ms: 5_000}])

    assert_receive {:activity,
                    %{
                      kind: "sandbox",
                      sandbox: "f-1",
                      state: :resuming,
                      previous: :suspended,
                      previous_ms: 4_000
                    }},
                   2_000

    states(seq, [%Actor{name: "f-1", state: :running, worker: "w1", updated_ms: 5_180}])

    assert_receive {:activity,
                    %{
                      kind: "sandbox",
                      state: :running,
                      previous: :resuming,
                      previous_ms: 180,
                      worker: "w1"
                    }},
                   2_000

    states(seq, [])
    assert_receive {:activity, %{kind: "sandbox", sandbox: "f-1", state: :deleted}}, 2_000
  end

  test "the snapshot holds the organization's sandboxes and workers", %{org: org} do
    stub(Bree.SubstrateMock, :list_actors, fn "acme" ->
      {:ok, [%Actor{name: "t-1", state: :running, worker: "w1", updated_ms: 7}]}
    end)

    snapshot = Activity.snapshot(org)
    assert [%{name: "t-1", state: :running, worker: "w1", since: 7}] = snapshot.sandboxes
    assert [%{name: "w1"}] = snapshot.workers
    assert snapshot.organization.slug == "acme"
  end
end
