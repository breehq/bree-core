defmodule Bree.ToolApprovalsClusterTest do
  @moduledoc """
  A retry of an asked tool call that lands on another core node attaches to
  the same approval, and the tool runs once. The test's rows are committed,
  since the peer has connections of its own, and removed when it ends.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Bree.{Approvals, Repo, Scope, TestCluster, TestMCPServer, Tools}
  alias Bree.Agents.Agent
  alias Bree.Approvals.Approval
  alias Bree.Tools.{Context, Policy}

  @moduletag timeout: 120_000
  @moduletag :capture_log
  @slug "tool-ask-cluster"

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Bree.Repo.Postgres, sandbox: false)
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
    clean()
    on_exit(&clean/0)

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Ask cluster", slug: @slug, atespace: @slug})

    Repo.put_org(org.id)

    ada =
      Repo.insert!(%Bree.Accounts.Principal{
        org_id: org.id,
        kind: "human",
        handle: "ada",
        name: "Ada",
        role: "owner"
      })

    {:ok, bob} = Bree.Fixtures.create_principal(org, %{kind: "human", handle: "bob", name: "Bob"})
    owner = Scope.new(org, ada)

    agent =
      Repo.insert!(%Agent{
        org_id: org.id,
        kind: "task",
        harness: "claude-code",
        sandbox_name: "task-ask-cluster",
        status: "ready"
      })

    mcp = start_supervised!({TestMCPServer, notify: self()})

    {:ok, _} =
      Bree.MCP.Servers.register(
        owner,
        %{"name" => "ext", "url" => TestMCPServer.mcp_url(mcp), "kinds" => ["task"]},
        "http://bree.test/cb"
      )

    {:ok, _} = Policy.add_rule(owner, %{"tool" => "ext__echo", "outcome" => "ask"})

    {peer, _node} = TestCluster.start()

    on_exit(fn ->
      try do
        :peer.stop(peer)
      catch
        :exit, _ -> :ok
      end
    end)

    %{org: org, bob: bob, peer: peer, ctx: %Context{agent: agent, org: org, principal: bob}}
  end

  defp clean do
    {:ok, conn} =
      Bree.Repo.Postgres.config()
      |> Keyword.take(~w(hostname port username password database)a)
      |> Postgrex.start_link()

    Postgrex.query!(conn, "SELECT set_config('bree.system', 'on', false)", [])

    Postgrex.query!(
      conn,
      "DELETE FROM oban_jobs WHERE args->>'org_id' IN (SELECT id::text FROM organizations WHERE slug = $1)",
      [@slug]
    )

    Postgrex.query!(conn, "DELETE FROM organizations WHERE slug = $1", [@slug])
    Postgrex.query!(conn, "DELETE FROM core_instances WHERE node LIKE 'bree-peer-%'", [])
    GenServer.stop(conn)
  end

  defp wait_for(fun, tries \\ 500) do
    case fun.() do
      nil when tries > 0 -> Process.sleep(20) && wait_for(fun, tries - 1)
      found -> found
    end
  end

  defp runs do
    receive do
      {:test_mcp, "tools/call", _, _} -> 1 + runs()
      {:test_mcp, _, _, _} -> runs()
    after
      0 -> 0
    end
  end

  test "a retry on another node waits on the same approval, and the tool runs once", ctx do
    here =
      Task.async(fn ->
        Repo.with_org(ctx.org.id, fn -> Tools.call(ctx.ctx, "ext__echo", %{"text" => "hi"}) end)
      end)

    a =
      wait_for(fn ->
        Repo.one(from a in Approval, where: a.kind == "tool_call" and a.status == "pending")
      end)

    there =
      Task.async(fn ->
        :peer.call(
          ctx.peer,
          TestCluster,
          :call_tool,
          [ctx.ctx, "ext__echo", %{"text" => "hi"}],
          60_000
        )
      end)

    wait_for(fn ->
      Repo.one(from e in Bree.Audit.Event, where: e.action == "tool.approval_joined", limit: 1)
    end)

    assert [%Approval{id: id}] = Repo.all(from a in Approval, where: a.kind == "tool_call")
    assert id == a.id
    _ = runs()

    {:ok, _} = Approvals.decide(Scope.new(ctx.org, ctx.bob), a.id, {:approve, "once"})

    assert {:ok, %Bree.MCP.Result{content: c1}} = Task.await(here, 30_000)
    assert {:ok, %Bree.MCP.Result{content: c2}} = Task.await(there, 30_000)
    assert c1 == c2
    assert runs() == 1
  end
end
