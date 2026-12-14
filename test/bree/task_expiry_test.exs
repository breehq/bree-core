defmodule Bree.TaskExpiryTest do
  @moduledoc """
  Tasks expire (ADR 0032): a day after their pull request closes, or after a
  time without activity, never while they work. Their sandbox is deleted
  holding the agent's claim, and a message to them says how to carry on.
  Jobs run as in production; agents talk to the fake runner.
  """
  use Bree.DataCase, async: false

  import Mox
  alias Bree.{Agents, Audit, Claims, FakeRunner, Repo, Scope, Tasks}
  alias Bree.Accounts.Principal
  alias Bree.Agents.{Agent, Server}
  alias Bree.Tasks.{Expiry, Task}
  alias Bree.Tools.Context

  @hour 3_600_000
  @day 24 * @hour

  setup :set_mox_global

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
    Req.Test.set_req_test_to_shared()
    start_supervised!(FakeRunner)
    previous = Application.get_env(:bree, Bree.Runner)
    Application.put_env(:bree, Bree.Runner, impl: FakeRunner)
    on_exit(fn -> Application.put_env(:bree, Bree.Runner, previous) end)
    on_exit(&Bree.Clock.reset/0)

    test = self()
    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)
    stub(Bree.SubstrateMock, :put_egress_policy, fn _, _, _ -> {:ok, %{}} end)
    stub(Bree.SubstrateMock, :suspend_actor, fn _, _, _ -> {:ok, %{}} end)

    stub(Bree.SubstrateMock, :delete_actor, fn _, name ->
      send(test, {:deleted, name})
      {:ok, %{}}
    end)

    stub(Bree.BuilderMock, :fetch_git, fn _org, _url, ref, _cred ->
      {:ok,
       %{
         tree: String.duplicate("a", 64),
         commit: String.duplicate("c", 40),
         ref: "refs/heads/" <> (ref || "main"),
         environments: [],
         digests: %{}
       }}
    end)

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {ada_user, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    {_, bob} = Bree.Fixtures.member!(org, "bob")
    Repo.put_org(org.id)
    repo = Bree.Fixtures.github!(org, ada)
    Bree.Fixtures.link_github!(ada_user, "ada")
    bree = Repo.insert!(%Principal{org_id: org.id, kind: "bree", handle: "bree", name: "Bree"})

    pr_state = start_supervised!({Elixir.Agent, fn -> "open" end})
    stub_github(pr_state)

    Repo.insert!(%Bree.Runtimes.Runtime{
      org_id: org.id,
      status: "ready",
      template: "sandbox-test",
      spec_digest: "test"
    })

    {:ok, _} =
      Bree.Secrets.put(Scope.new(org, ada), "anthropic", "anthropic_oauth_token", "sk-ant-oat")

    start_supervised!(Bree.TestJobs)

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Bree.Agents.ServerSupervisor),
          do: DynamicSupervisor.terminate_child(Bree.Agents.ServerSupervisor, pid)
    end)

    %{org: org, ada: ada, bob: bob, bree: bree, repo: repo, pr_state: pr_state}
  end

  # GitHub for acme/api: ada can read it, and pull request 7 of branch
  # `feature` is in the state `pr_state` holds.
  defp stub_github(pr_state) do
    Req.Test.stub(Bree.GitProviders.GitHub.App, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/app/installations/" <> _} ->
          conn
          |> Plug.Conn.put_status(201)
          |> Req.Test.json(%{token: "ghs_inst", expires_at: "x"})

        {"GET", "/repositories/555"} ->
          Req.Test.json(conn, %{id: 555, permissions: %{pull: true}})

        {"GET", "/repositories/555/pulls/7"} ->
          state = Elixir.Agent.get(pr_state, & &1)

          Req.Test.json(conn, %{
            number: 7,
            html_url: "https://github.com/acme/api/pull/7",
            head: %{ref: "feature", repo: %{id: 555}},
            state: if(state == "open", do: "open", else: "closed"),
            merged: state == "merged"
          })
      end
    end)
  end

  defp start_task(ctx, intent \\ "do it", attrs \\ %{}) do
    attrs = Map.merge(%{title: "Work", intent: intent, repository: "acme/api"}, attrs)
    {:ok, task} = Tasks.start(ctx.ada, attrs)
    task
  end

  # The task's run is over and its agent's coordinator has suspended it and stopped.
  defp settled(task) do
    wait_until(fn -> Repo.reload(task).status in ["idle", "failed"] end)
    wait_until(fn -> Server.whereis(task.agent_id) == nil end)
    Repo.reload(task)
  end

  defp pull_request(ctx, action, state) do
    Elixir.Agent.update(ctx.pr_state, fn _ -> state end)

    body = %{
      "action" => action,
      "number" => 7,
      "pull_request" => %{"number" => 7, "merged" => state == "merged"},
      "repository" => %{"id" => 555},
      "installation" => %{"id" => 7}
    }

    assert :accepted =
             Bree.GitWebhooks.receive(
               Bree.GitProviders.GitHub,
               %{id: Ecto.UUID.generate(), event: "pull_request"},
               Jason.encode!(body)
             )
  end

  defp audits(action), do: Repo.all(from e in Audit.Event, where: e.action == ^action)

  defp ended_events(task) do
    Repo.all(
      from e in Bree.Events.Event,
        where: e.type == "task.ended" and fragment("?->>'id'", e.payload) == ^task.id,
        order_by: e.seq
    )
    |> Enum.map(& &1.payload)
  end

  defp wait_until(fun, tries \\ 300) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end

  test "a task whose pull request was merged expires a day later, and its sandbox is deleted",
       ctx do
    task = start_task(ctx, "do it", %{pull_request: 7})
    assert task.branch == "feature"
    task = settled(task)
    agent = Repo.get!(Agent, task.agent_id)

    pull_request(ctx, "closed", "merged")
    wait_until(fn -> Repo.reload(task).pull_request_closed_at != nil end)

    Bree.Clock.advance(23 * @hour)
    :ok = Expiry.sweep()
    assert Repo.reload(task).status == "idle"

    Bree.Clock.advance(2 * @hour)
    :ok = Expiry.sweep()
    task = Repo.reload(task)
    assert task.status == "expired"
    assert task.expired_reason == "pull_request_closed"

    [audit] = audits("task.expired")
    assert audit.principal_id == ctx.bree.id
    assert audit.subject_id == task.id
    assert audit.data["reason"] == "pull_request_closed"

    sandbox = agent.sandbox_name
    assert_receive {:deleted, ^sandbox}, 2_000
    wait_until(fn -> Repo.reload(agent).status == "deleted" end)
    [deleted] = audits("agent.sandbox_deleted")
    assert deleted.principal_id == ctx.bree.id
    assert deleted.agent_id == agent.id
    assert deleted.data["sandboxes"] == [sandbox]

    assert [%{"status" => "idle"}, %{"status" => "expired", "reason" => "pull_request_closed"}] =
             ended_events(task)

    # Its record and history stay.
    assert Tasks.status(task).expired.reason == "pull_request_closed"
    assert Tasks.status(task).sandbox == "deleted"
    assert Agents.runs_count(agent.id) == 1

    # Swept again, nothing more happens.
    :ok = Expiry.sweep()
    refute_receive {:deleted, _}, 200
    assert length(audits("agent.sandbox_deleted")) == 1
  end

  test "a reopened pull request puts the task back on its inactivity period", ctx do
    task = start_task(ctx, "do it", %{pull_request: 7}) |> settled()

    pull_request(ctx, "closed", "closed")
    wait_until(fn -> Repo.reload(task).pull_request_closed_at != nil end)
    pull_request(ctx, "reopened", "open")
    wait_until(fn -> Repo.reload(task).pull_request_closed_at == nil end)

    Bree.Clock.advance(2 * @day)
    :ok = Expiry.sweep()
    assert Repo.reload(task).status == "idle"
  end

  test "a message after the pull request closed gives the task another day", ctx do
    task = start_task(ctx, "do it", %{pull_request: 7}) |> settled()
    pull_request(ctx, "closed", "merged")
    wait_until(fn -> Repo.reload(task).pull_request_closed_at != nil end)

    Bree.Clock.advance(20 * @hour)
    {:ok, _} = Tasks.message(Repo.reload(task), ctx.ada, "one more thing", "human")
    task = settled(task)

    Bree.Clock.advance(10 * @hour)
    :ok = Expiry.sweep()
    assert Repo.reload(task).status == "idle"

    Bree.Clock.advance(15 * @hour)
    :ok = Expiry.sweep()
    assert Repo.reload(task).status == "expired"
    wait_until(fn -> Repo.get!(Agent, task.agent_id).status == "deleted" end)
  end

  test "a task untouched for 14 days expires, and the organization's settings change the period",
       ctx do
    task = start_task(ctx) |> settled()

    Bree.Clock.advance(13 * @day)
    :ok = Expiry.sweep()
    assert Repo.reload(task).status == "idle"

    Bree.Clock.advance(@day + 60_000)
    :ok = Expiry.sweep()
    assert %Task{status: "expired", expired_reason: "inactive"} = Repo.reload(task)
    wait_until(fn -> Repo.get!(Agent, task.agent_id).status == "deleted" end)

    assert {:error, :not_an_owner} =
             Tasks.put_settings(Scope.new(ctx.org, ctx.bob), %{inactive_hours: 2})

    assert {:error, %Ecto.Changeset{}} =
             Tasks.put_settings(Scope.new(ctx.org, ctx.ada), %{inactive_hours: 0})

    assert {:ok, _} = Tasks.put_settings(Scope.new(ctx.org, ctx.ada), %{inactive_hours: 2})

    assert Tasks.settings_in_effect(ctx.org.id) == %{
             pull_request_closed_hours: 24,
             inactive_hours: 2
           }

    assert [%{principal_id: ada_id}] = audits("task.settings_changed")
    assert ada_id == ctx.ada.id

    other = start_task(ctx, "do it", %{new: true}) |> settled()
    Bree.Clock.advance(@hour)
    :ok = Expiry.sweep()
    assert Repo.reload(other).status == "idle"

    Bree.Clock.advance(@hour + 60_000)
    :ok = Expiry.sweep()
    assert Repo.reload(other).status == "expired"
    wait_until(fn -> Repo.get!(Agent, other.agent_id).status == "deleted" end)

    assert {:ok, _} =
             Tasks.put_settings(Scope.new(ctx.org, ctx.ada), %{
               pull_request_closed_hours: 0,
               inactive_hours: nil
             })

    assert Tasks.settings_in_effect(ctx.org.id) == %{
             pull_request_closed_hours: 0,
             inactive_hours: 336
           }
  end

  test "a working task never expires, however long its run", ctx do
    task = start_task(ctx, "hold until told")
    agent = Repo.get!(Agent, task.agent_id)
    wait_until(fn -> Agents.open_run(agent.id) != nil end)

    Bree.Clock.advance(30 * @day)
    :ok = Expiry.sweep()
    assert Repo.reload(task).status == "working"

    # Even marked idle, an agent with a run open isn't expired.
    Repo.update_all(from(t in Task, where: t.id == ^task.id), set: [status: "idle"])
    assert {:ok, :busy} = Tasks.expire(Repo.reload(task), "inactive")
    Repo.update_all(from(t in Task, where: t.id == ^task.id), set: [status: "working"])

    {:ok, _} = Tasks.message(Repo.reload(task), ctx.ada, "that's enough", "human")
    task = settled(task)

    # Its run just ended: it's active again.
    :ok = Expiry.sweep()
    assert Repo.reload(task).status == "idle"
    refute_receive {:deleted, _}, 100

    Bree.Clock.advance(15 * @day)
    :ok = Expiry.sweep()
    assert Repo.reload(task).status == "expired"
    wait_until(fn -> Repo.reload(agent).status == "deleted" end)
  end

  test "a message to an expired task says what happened and how to carry on", ctx do
    task = start_task(ctx, "do it", %{base: "feature"}) |> settled()
    Bree.Clock.advance(15 * @day)
    :ok = Expiry.sweep()
    task = Repo.reload(task)
    assert task.status == "expired"

    assert {:error, {:expired, _}} = Tasks.message(task, ctx.ada, "more", "human")
    notice = Tasks.expired_notice(task)
    assert notice =~ "expired on"
    assert notice =~ "nothing happened in it for 14 days"
    assert notice =~ "start a new task on branch feature of acme/api"

    front = %Agent{id: Ecto.UUID.generate(), kind: "front", conversation_id: nil}
    tool = %Context{agent: front, org: ctx.org, principal: ctx.ada}

    assert {:error, text} =
             Bree.Tools.Tasks.MessageTask.call(tool, %{"task_id" => task.id, "message" => "more"})

    assert text =~ "Its sandbox was deleted"
    assert text =~ ~s(start_task with repository: "acme/api", base: "feature")

    # Stopping or cancelling it changes nothing; it isn't offered to continue.
    assert {:ok, %Task{status: "expired"}} = Tasks.cancel(task, ctx.ada)
    assert {:ok, %Task{status: "expired"}} = Tasks.stop(task, ctx.ada)
    assert Tasks.continuable(ctx.org.id, ctx.ada, nil, ctx.repo, "feature") == []

    assert {:ok, %Task{status: "working", branch: "feature"} = again} =
             Tasks.start(ctx.ada, %{
               title: "Again",
               intent: "carry on",
               repository: "acme/api",
               base: "feature"
             })

    settled(again)
    wait_until(fn -> Repo.get!(Agent, task.agent_id).status == "deleted" end)
  end

  test "a sandbox is deleted only when no coordinator holds its agent, on any node", ctx do
    task = start_task(ctx) |> settled()
    agent = Repo.get!(Agent, task.agent_id)

    # Another live node owns the agent's coordinator.
    other = Ecto.UUID.generate()

    Repo.query!(
      "INSERT INTO core_instances (id, node, version, started_at, heartbeat_at) VALUES ($1, 'other@host', '0', now(), now())",
      [Ecto.UUID.dump!(other)]
    )

    {:ok, claim} = Claims.acquire("agent", agent.id, ctx.org.id)

    Repo.query!(
      "UPDATE coordinator_claims SET instance_id = $1 WHERE kind = 'agent' AND key = $2",
      [Ecto.UUID.dump!(other), claim.key]
    )

    Bree.Clock.advance(15 * @day)
    :ok = Expiry.sweep()
    assert Repo.reload(task).status == "expired"
    refute_receive {:deleted, _}, 300
    assert Repo.reload(agent).status == "ready"

    # That node is gone: the next sweep deletes the sandbox.
    Repo.query!(
      "UPDATE core_instances SET heartbeat_at = now() - interval '1 hour' WHERE id = $1",
      [Ecto.UUID.dump!(other)]
    )

    :ok = Expiry.sweep()
    sandbox = agent.sandbox_name
    assert_receive {:deleted, ^sandbox}, 2_000
    wait_until(fn -> Repo.reload(agent).status == "deleted" end)

    # A message that reaches the deleted agent anyway fails with why.
    {:ok, m} = Agents.send_message(Repo.reload(agent), ctx.ada, "hello?", "human")
    wait_until(fn -> Repo.reload(m).status == "failed" end)
    assert Repo.reload(m).error == "the agent's sandbox was deleted"
  end

  test "a cancelled task's sandbox is deleted once its agent is quiet", ctx do
    task = start_task(ctx) |> settled()
    agent = Repo.get!(Agent, task.agent_id)
    {:ok, _} = Tasks.cancel(task, ctx.ada)

    # Cancelling asked its coordinator to stop the work; it's busy until it stops again.
    wait_until(fn -> Server.whereis(task.agent_id) == nil end)
    :ok = Expiry.sweep()
    sandbox = agent.sandbox_name
    assert_receive {:deleted, ^sandbox}, 2_000
    wait_until(fn -> Repo.reload(agent).status == "deleted" end)
    assert [%{data: %{"reason" => "task cancelled"}}] = audits("agent.sandbox_deleted")
    assert Repo.reload(task).status == "cancelled"
  end
end
