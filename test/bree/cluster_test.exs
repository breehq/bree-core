defmodule Bree.ClusterTest do
  @moduledoc """
  Two core nodes on one database (ADR 0028): the test's node and a peer. The
  test's rows are committed, since the peer has connections of its own, and
  removed when it ends.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import Mox
  alias Bree.{Agents, Claims, Conversations, Repo, Scope, TestCluster}
  alias Bree.Agents.Run
  alias Bree.Conversations.Message

  @moduletag timeout: 120_000
  @moduletag :capture_log
  @slug "cluster-test"

  setup :set_mox_global

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Bree.Repo.Postgres, sandbox: false)
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
    start_supervised!(Bree.FakeRunner)
    previous = Application.get_env(:bree, Bree.Runner)
    Application.put_env(:bree, Bree.Runner, impl: Bree.FakeRunner)
    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)
    stub(Bree.SubstrateMock, :put_egress_policy, fn _, _, _ -> {:ok, %{}} end)
    stub(Bree.SubstrateMock, :suspend_actor, fn _, _, _ -> {:ok, %{}} end)

    clean()

    on_exit(fn ->
      Application.put_env(:bree, Bree.Runner, previous)

      for {_, pid, _, _} <- DynamicSupervisor.which_children(Bree.Agents.ServerSupervisor),
          do: DynamicSupervisor.terminate_child(Bree.Agents.ServerSupervisor, pid)

      clean()
    end)

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Cluster", slug: @slug, atespace: @slug})

    Repo.put_org(org.id)
    {:ok, ada} = Bree.Fixtures.create_principal(org, %{kind: "human", handle: "ada", name: "Ada"})

    Repo.insert!(%Bree.Runtimes.Runtime{
      org_id: org.id,
      status: "ready",
      template: "sandbox-test",
      spec_digest: "test"
    })

    scope = Scope.new(org, ada)
    {:ok, _} = Bree.Secrets.put(scope, "anthropic", "anthropic_oauth_token", "sk-ant-oat-test")
    {peer, node} = TestCluster.start()
    %{org: org, ada: ada, scope: scope, peer: peer, node: node}
  end

  # The test's organization and everything of it, and the instances of peers that are gone.
  defp clean do
    {:ok, conn} =
      Bree.Repo.Postgres.config()
      |> Keyword.take(~w(hostname port username password database)a)
      |> Postgrex.start_link()

    Postgrex.query!(conn, "SELECT set_config('bree.system', 'on', false)", [])
    Postgrex.query!(conn, "DELETE FROM organizations WHERE slug = $1", [@slug])
    Postgrex.query!(conn, "DELETE FROM core_instances WHERE node LIKE 'bree-peer-%'", [])
    GenServer.stop(conn)
  end

  defp wait_until(fun, tries \\ 500) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  defp run_of(message) do
    case Repo.reload(message).run_id do
      nil -> nil
      id -> Repo.get!(Run, id)
    end
  end

  defp os_signal(os_pid, signal), do: {_, 0} = System.cmd("kill", ["-#{signal}", os_pid])

  test "an agent's owner is reached from another node; paused past its lease, it's replaced and does nothing more",
       ctx do
    # The peer starts the conversation, so the peer owns its front agent.
    conv = :peer.call(ctx.peer, TestCluster, :create_conversation, [ctx.org, ctx.ada], 30_000)
    front = conv.front_agent
    target = {ctx.org.atespace, front.actor_name}
    wait_until(fn -> Claims.owner_node("agent", front.id) == ctx.node end)
    {peer_instance, server} = :peer.call(ctx.peer, TestCluster, :state, [front.id])
    assert is_pid(server)
    owned_at = Claims.epoch("agent", front.id)

    # A message taken on this node reaches the agent's server on the peer.
    {:ok, hello} = Conversations.say(ctx.scope, conv, "hello")
    wait_until(fn -> match?(%Run{status: "completed"}, run_of(hello)) end)
    assert Agents.Server.whereis(front.id) == nil
    assert Bree.FakeRunner.epoch(target) == owned_at

    {:ok, held} = Conversations.say(ctx.scope, conv, "hold on")
    wait_until(fn -> Repo.reload(held).status == "inserted" end)
    wait_until(fn -> Agents.cursor(front.id) == length(Bree.FakeRunner.log(target)) end)

    # The peer stops running, as a stalled VM does, for longer than its lease.
    os_pid = to_string(:peer.call(ctx.peer, :os, :getpid, []))
    os_signal(os_pid, "STOP")
    Process.sleep(trunc(Bree.Instance.lease_s() * 1000) + 1_000)
    assert Claims.owner_node("agent", front.id) == nil

    # This node takes the agent over, and carries its run on.
    Agents.Sweeper.sweep()
    wait_until(fn -> Claims.owner_node("agent", front.id) == node() end)
    {:ok, steer} = Conversations.say(ctx.scope, conv, "carry on here")
    wait_until(fn -> match?(%Run{status: "completed"}, run_of(steer)) end)
    assert run_of(steer).id == run_of(held).id
    taken_at = Claims.epoch("agent", front.id)
    assert taken_at > owned_at
    assert Bree.FakeRunner.epoch(target) == taken_at

    # Work arrives that nobody has taken yet, and the peer wakes believing the agent is its own.
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Agents.ServerSupervisor),
        do: DynamicSupervisor.terminate_child(Agents.ServerSupervisor, pid)

    {:ok, waiting} =
      %Message{
        org_id: front.org_id,
        conversation_id: front.conversation_id,
        agent_id: front.id,
        principal_id: ctx.ada.id,
        source: "human",
        status: "queued"
      }
      |> Message.changeset(%{body: "not for the old owner"})
      |> Repo.insert()

    before =
      {Agents.cursor(front.id), length(Bree.FakeRunner.log(target)), Repo.aggregate(Run, :count)}

    os_signal(os_pid, "CONT")
    :peer.call(ctx.peer, TestCluster, :poke, [front.id])

    wait_until(fn ->
      {instance, server} = :peer.call(ctx.peer, TestCluster, :state, [front.id])
      instance != peer_instance and server == nil
    end)

    # Nothing it did took effect: not in the database, not in the sandbox.
    assert Repo.reload(waiting).status == "queued"

    assert {Agents.cursor(front.id), length(Bree.FakeRunner.log(target)),
            Repo.aggregate(Run, :count)} == before

    assert Bree.FakeRunner.epoch(target) == taken_at
    refute Repo.exists?(from c in Claims.Claim, where: c.instance_id == ^peer_instance)
  end
end
