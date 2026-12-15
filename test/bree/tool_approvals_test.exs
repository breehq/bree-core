defmodule Bree.ToolApprovalsTest do
  use BreeWeb.ConnCase, async: false

  @moduletag :capture_log

  import Ecto.Query
  alias Bree.{Approvals, InstanceSecrets, People, Repo, Scope, Slack, TestMCPServer, Tools}
  alias Bree.Agents.Agent
  alias Bree.Approvals.Approval
  alias Bree.Tools.{Context, Policy}

  @team "T0ASK"

  setup do
    Req.Test.set_req_test_to_shared()

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {ada_user, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    {bob_user, bob} = Bree.Fixtures.member!(org, "bob")
    {cat_user, cat} = Bree.Fixtures.member!(org, "cat")
    repo = Bree.Fixtures.github!(org, ada)
    Repo.put_org(org.id)
    owner = Scope.new(org, ada)

    Repo.system(fn ->
      Repo.insert!(%Slack.App{
        app_id: "A1",
        client_id: "1.2",
        name: "Bree",
        created_by_id: ada_user.id
      })
    end)

    InstanceSecrets.put("slack.client_secret", "client-secret", nil)
    stub_slack()
    {:ok, connection} = Slack.install(owner, "code", "https://bree.test/slack/installed")

    for {user, subject} <- [{ada_user, "UADA"}, {bob_user, "UBOB"}, {cat_user, "UCAT"}],
        do:
          {:ok, _} =
            People.link_identity(user.id, %{
              provider: "slack:" <> @team,
              subject: subject,
              login: subject
            })

    conv = Repo.insert!(%Bree.Conversations.Conversation{org_id: org.id, created_by_id: bob.id})

    agent =
      Repo.insert!(%Agent{
        org_id: org.id,
        kind: "task",
        harness: "claude-code",
        sandbox_name: "task-ask",
        status: "ready"
      })

    task =
      Repo.insert!(%Bree.Tasks.Task{
        org_id: org.id,
        conversation_id: conv.id,
        agent_id: agent.id,
        requested_by_id: bob.id,
        repository_id: repo.id,
        environment: "web",
        ref: "refs/heads/main",
        commit: String.duplicate("c", 40),
        title: "Triage bugs",
        intent: "File the bugs we found",
        status: "working"
      })

    mcp = start_supervised!({TestMCPServer, notify: self()})

    {:ok, _} =
      Bree.MCP.Servers.register(
        owner,
        %{"name" => "ext", "url" => TestMCPServer.mcp_url(mcp), "kinds" => ["task"]},
        "http://bree.test/cb"
      )

    flush()

    %{
      org: org,
      ada: ada,
      bob: bob,
      cat: cat,
      bob_user: bob_user,
      ada_user: ada_user,
      owner: owner,
      conv: conv,
      task: task,
      agent: agent,
      connection: connection,
      ctx: %Context{agent: agent, org: org, principal: bob, repository: repo}
    }
  end

  defp stub_slack do
    test = self()

    Req.Test.stub(Slack.API, fn conn ->
      method = conn.request_path |> String.split("/") |> List.last()
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      params =
        if String.starts_with?(body, "{"), do: Jason.decode!(body), else: URI.decode_query(body)

      send(test, {:slack, method, params})

      answer =
        case method do
          "oauth.v2.access" ->
            %{
              ok: true,
              access_token: "xoxb-1",
              refresh_token: "xoxe-1",
              expires_in: 43_200,
              bot_user_id: "UBREE",
              app_id: "A1",
              team: %{id: @team, name: "Acme Slack"},
              is_enterprise_install: false
            }

          "chat.postMessage" ->
            %{
              ok: true,
              channel: "D" <> params["channel"],
              ts: "1.#{System.unique_integer([:positive])}"
            }

          _ ->
            %{ok: true}
        end

      Req.Test.json(conn, answer)
    end)
  end

  defp flush do
    receive do
      {:slack, _, _} -> flush()
      {:test_mcp, _, _, _} -> flush()
    after
      0 -> :ok
    end
  end

  defp ask_rule!(ctx, attrs \\ %{}) do
    {:ok, rule} =
      Policy.add_rule(ctx.owner, Map.merge(%{"tool" => "ext__echo", "outcome" => "ask"}, attrs))

    rule
  end

  defp call_async(ctx, args \\ %{"text" => "hi"}) do
    Task.async(fn ->
      Repo.with_org(ctx.org.id, fn -> Tools.call(ctx.ctx, "ext__echo", args) end)
    end)
  end

  defp pending!(ctx) do
    wait_for(fn ->
      Repo.one(
        from a in Approval,
          where: a.agent_id == ^ctx.agent.id and a.kind == "tool_call" and a.status == "pending"
      )
    end)
  end

  defp wait_for(fun, tries \\ 100) do
    case fun.() do
      nil when tries > 0 ->
        Process.sleep(20)
        wait_for(fun, tries - 1)

      found ->
        found
    end
  end

  defp click(ctx, user, action_id) do
    payload = %{"user" => %{"id" => user}, "channel" => %{"id" => "D" <> user}}
    Approvals.Slack.click(ctx.connection, payload, %{"action_id" => action_id})
  end

  defp texts(%Bree.MCP.Result{content: c}), do: Enum.map(c, & &1["text"])

  test "the person the agent acts for is asked in Slack; approving lets the call through", ctx do
    ask_rule!(ctx)
    call = call_async(ctx)
    a = pending!(ctx)

    assert a.deciders == "person" and a.principal_id == ctx.bob.id
    assert a.task_id == ctx.task.id and a.conversation_id == ctx.conv.id
    assert a.details["tool"] == "ext__echo" and a.details["server"] == "ext"
    assert a.details["arguments"] == %{"text" => "hi"}
    assert a.context["task"]["title"] == "Triage bugs"
    assert DateTime.diff(a.expires_at, a.inserted_at) in 599..600

    assert_receive {:slack, "chat.postMessage", %{"channel" => "UBOB"} = dm}
    refute_received {:slack, "chat.postMessage", %{"channel" => "UADA"}}
    [section, actions] = Jason.decode!(dm["blocks"])
    assert section["text"]["text"] =~ "Bob's task agent wants to call `ext__echo`"
    assert section["text"]["text"] =~ "from the ext MCP server"
    assert section["text"]["text"] =~ "Triage bugs"

    assert Enum.map(actions["elements"], & &1["action_id"]) == [
             "bree_approval:approve:once:" <> a.id,
             "bree_approval:approve:session:" <> a.id,
             "bree_approval:decline:" <> a.id
           ]

    # Not the call's to decide: an owner, when the person decides.
    :ok = click(ctx, "UADA", "bree_approval:approve:once:" <> a.id)

    assert_receive {:slack, "chat.postMessage",
                    %{"text" => "You can't decide this one: only the person" <> _}}

    :ok = click(ctx, "UBOB", "bree_approval:approve:once:" <> a.id)
    assert {:ok, result} = Task.await(call)
    assert List.last(texts(result)) == "hi"
    assert_receive {:slack, "chat.postMessage", %{"text" => "Approved. The call goes ahead."}}

    assert %Approval{status: "approved", decision: "once"} = Repo.reload(a)

    assert %{outcome: "ok", data: %{"policy" => "ask", "approval_id" => approval_id}} =
             Repo.one!(from e in Bree.Audit.Event, where: e.action == "tool.call")

    assert approval_id == a.id
    assert [_] = Repo.all(from e in Bree.Audit.Event, where: e.action == "tool.approved")

    # Once means once: the next call asks again.
    call = call_async(ctx, %{"text" => "hi again"})
    again = pending!(ctx)
    assert again.id != a.id
    {:ok, _} = Approvals.decide(Scope.new(ctx.org, ctx.bob), again.id, :decline)

    assert {:error, "Bob declined your call of ext__echo, so it didn't run." <> _} =
             Task.await(call)
  end

  test "allowed for the session, later calls by the same agent go ahead without asking", ctx do
    ask_rule!(ctx)
    call = call_async(ctx)
    a = pending!(ctx)
    :ok = click(ctx, "UBOB", "bree_approval:approve:session:" <> a.id)
    assert {:ok, _} = Task.await(call)

    assert {:ok, _} = Tools.call(ctx.ctx, "ext__echo", %{"text" => "second"})
    assert Repo.aggregate(from(a in Approval, where: a.kind == "tool_call"), :count) == 1

    # A deny still wins over the session's approval.
    {:ok, _} =
      Policy.add_rule(ctx.owner, %{
        "tool" => "ext__echo",
        "outcome" => "deny",
        "kinds" => ["task"]
      })

    assert {:error, "the organization's tool policy doesn't allow" <> _} =
             Tools.call(ctx.ctx, "ext__echo", %{"text" => "x"})
  end

  test "nobody answering in time declines the call, and the agent is told", ctx do
    ask_rule!(ctx, %{"timeout_seconds" => 10})
    call = call_async(ctx)
    a = pending!(ctx)
    Repo.update!(Ecto.Changeset.change(a, expires_at: DateTime.add(DateTime.utc_now(), -1)))

    assert {:error,
            "Nobody approved your call of ext__echo within 10 seconds, so it was declined" <> _} =
             Task.await(call)

    assert %Approval{status: "expired"} = Repo.reload(a)
    refute_received {:test_mcp, "tools/call", _, _}
    assert [_] = Repo.all(from e in Bree.Audit.Event, where: e.action == "tool.approval_expired")

    assert %{outcome: "denied", data: %{"policy" => "ask"}} =
             Repo.one!(from e in Bree.Audit.Event, where: e.action == "tool.call")

    # The message that asked shows what happened.
    assert_enqueued_close(a)
  end

  test "a rule may require an owner, who is asked instead", ctx do
    ask_rule!(ctx, %{"approvers" => "owners"})
    call = call_async(ctx)
    a = pending!(ctx)
    assert a.deciders == "owners"
    assert_receive {:slack, "chat.postMessage", %{"channel" => "UADA"}}
    refute_received {:slack, "chat.postMessage", %{"channel" => "UBOB"}}

    assert {:error, {:forbidden, "only an owner can decide this"}} =
             Approvals.decide(Scope.new(ctx.org, ctx.bob), a.id, {:approve, "once"})

    {:ok, _} = Approvals.decide(ctx.owner, a.id, {:approve, nil})
    assert {:ok, _} = Task.await(call)
  end

  test "an agent working for nobody has its calls decided by owners", ctx do
    ask_rule!(ctx)

    call =
      Task.async(fn ->
        Repo.with_org(ctx.org.id, fn ->
          Tools.call(%{ctx.ctx | principal: nil}, "ext__echo", %{"text" => "x"})
        end)
      end)

    a = pending!(ctx)
    assert a.deciders == "owners"
    {:ok, _} = Approvals.decide(ctx.owner, a.id, :decline)
    assert {:error, "Ada declined" <> _} = Task.await(call)
  end

  test "approvals are listed and decided through the API", ctx do
    ask_rule!(ctx)
    call = call_async(ctx)
    a = pending!(ctx)

    bob =
      build_conn()
      |> put_req_header(
        "authorization",
        "Bearer " <> Bree.Fixtures.token!(ctx.bob_user, ~w(read write))
      )
      |> put_req_header("bree-org", "acme")

    body = bob |> get("/api/v0/approvals") |> json_response(200)

    assert [
             %{
               "id" => id,
               "kind" => "tool_call",
               "options" => ["once", "session"],
               "may_decide" => true
             }
           ] =
             body["approvals"]

    assert id == a.id

    assert [_] =
             get(bob, "/api/v0/approvals?task=#{ctx.task.id}")
             |> json_response(200)
             |> Map.fetch!("approvals")

    assert [_] =
             get(bob, "/api/v0/approvals?conversation=#{ctx.conv.id}")
             |> json_response(200)
             |> Map.fetch!("approvals")

    assert [] =
             get(bob, "/api/v0/approvals?kind=network_access")
             |> json_response(200)
             |> Map.fetch!("approvals")

    assert %{"approval" => %{"title" => "Call ext__echo", "for" => "Bob"}} =
             bob |> get("/api/v0/approvals/#{a.id}") |> json_response(200)

    assert %{"error" => "invalid"} =
             bob
             |> post("/api/v0/approvals/#{a.id}/approve", %{option: "forever"})
             |> json_response(422)

    assert %{"approval" => %{"status" => "approved", "decision" => "session"}} =
             bob
             |> post("/api/v0/approvals/#{a.id}/approve", %{option: "session"})
             |> json_response(200)

    assert {:ok, _} = Task.await(call)

    assert %{"error" => "not_pending"} =
             bob |> post("/api/v0/approvals/#{a.id}/decline") |> json_response(409)

    # Cat can't see Bob's approvals; an owner sees every one.
    cat =
      build_conn()
      |> put_req_header(
        "authorization",
        "Bearer " <>
          Bree.Fixtures.token!(
            Repo.system(fn -> Repo.get!(Bree.People.User, ctx.cat.user_id) end),
            ~w(read write)
          )
      )
      |> put_req_header("bree-org", "acme")

    assert %{"approvals" => []} = cat |> get("/api/v0/approvals?status=all") |> json_response(200)
    assert get(cat, "/api/v0/approvals/#{a.id}") |> json_response(404)

    ada =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> Bree.Fixtures.token!(ctx.ada_user))
      |> put_req_header("bree-org", "acme")

    assert %{"approvals" => [%{"may_decide" => false}]} =
             ada |> get("/api/v0/approvals?status=all") |> json_response(200)
  end

  test "a task that ends ends its pending approvals, and the waiting call", ctx do
    ask_rule!(ctx)
    call = call_async(ctx)
    a = pending!(ctx)
    task = ctx.task |> Ecto.Changeset.change(status: "cancelled") |> Repo.update!()
    Approvals.task_ended(task.org_id, task.id)

    assert {:error, "Your call of ext__echo didn't run: its approval is ended."} =
             Task.await(call)

    assert %Approval{status: "ended"} = Repo.reload(a)
  end

  test "the platform view shows the policy as it applies to the agent", ctx do
    ask_rule!(ctx)

    {:ok, view} = Bree.Tools.ToolPolicy.call(ctx.ctx, %{})

    assert %{outcome: "ask", approvers: "person"} =
             Enum.find(view.tools, &(&1.tool == "ext__echo"))

    assert %{outcome: "allow"} = Enum.find(view.tools, &(&1.tool == "ext__add"))
    assert [%{name: "ext", auth: "none"}] = view.servers
    assert view.you.kind == "task"
  end

  defp tools_calls do
    receive do
      {:test_mcp, "tools/call", params, _} -> [params | tools_calls()]
      {:test_mcp, _, _, _} -> tools_calls()
      {:slack, _, _} -> tools_calls()
    after
      0 -> []
    end
  end

  defp tool_approvals, do: Repo.all(from a in Approval, where: a.kind == "tool_call")

  defp events(action), do: Repo.all(from e in Bree.Audit.Event, where: e.action == ^action)

  describe "a retry of the same call" do
    test "while it's pending waits on the same approval, and the tool runs once for both", ctx do
      ask_rule!(ctx)
      first = call_async(ctx, %{"text" => "hi"})
      a = pending!(ctx)
      retry = call_async(ctx, %{"text" => "hi"})
      wait_for(fn -> List.first(events("tool.approval_joined")) end)

      assert [%Approval{id: id}] = tool_approvals()
      assert id == a.id

      assert [%{subject_id: ^id, data: %{"tool" => "ext__echo", "status" => "pending"}}] =
               events("tool.approval_joined")

      flush()
      {:ok, _} = Approvals.decide(Scope.new(ctx.org, ctx.bob), a.id, {:approve, "once"})

      assert {:ok, r1} = Task.await(first)
      assert {:ok, r2} = Task.await(retry)
      assert texts(r1) == texts(r2)
      assert List.last(texts(r1)) == "hi"
      assert [_] = tools_calls()

      calls = events("tool.call")
      assert length(calls) == 2
      assert Enum.all?(calls, &(&1.outcome == "ok" and &1.data["approval_id"] == a.id))
      assert [%{data: %{"joined" => true}}] = Enum.filter(calls, & &1.data["joined"])
      assert [_] = Enum.filter(calls, & &1.data["reused"])
    end

    test "after it was approved and ran gets its result without running it again", ctx do
      ask_rule!(ctx)
      first = call_async(ctx, %{"text" => "once"})
      a = pending!(ctx)
      {:ok, _} = Approvals.decide(Scope.new(ctx.org, ctx.bob), a.id, {:approve, "once"})
      assert {:ok, result} = Task.await(first)
      assert [_] = tools_calls()

      assert {:ok, again} = Tools.call(ctx.ctx, "ext__echo", %{"text" => "once"})
      assert texts(again) == texts(result)
      assert [] = tools_calls()
      assert [_] = tool_approvals()

      assert [%{data: %{"status" => "approved"}}] = events("tool.approval_joined")

      # Once its decision is a few minutes old, the same call is asked about again.
      Repo.update!(
        Ecto.Changeset.change(Repo.reload(a), decided_at: DateTime.add(DateTime.utc_now(), -600))
      )

      later = call_async(ctx, %{"text" => "once"})
      new = pending!(ctx)
      assert new.id != a.id
      {:ok, _} = Approvals.decide(Scope.new(ctx.org, ctx.bob), new.id, :decline)
      assert {:error, "Bob declined" <> _} = Task.await(later)
    end

    test "after it was declined gets the same decline", ctx do
      ask_rule!(ctx)
      first = call_async(ctx)
      a = pending!(ctx)
      {:ok, _} = Approvals.decide(Scope.new(ctx.org, ctx.bob), a.id, :decline)
      assert {:error, message} = Task.await(first)
      assert message =~ "Bob declined your call of ext__echo"

      assert {:error, ^message} = Tools.call(ctx.ctx, "ext__echo", %{"text" => "hi"})
      assert [_] = tool_approvals()
      assert [] = tools_calls()

      assert [%{outcome: "denied", data: %{"joined" => true}}] =
               Enum.filter(events("tool.call"), & &1.data["joined"])
    end

    test "approved for the session gets the asked call's result; other calls run", ctx do
      ask_rule!(ctx)
      first = call_async(ctx, %{"text" => "a"})
      a = pending!(ctx)
      {:ok, _} = Approvals.decide(Scope.new(ctx.org, ctx.bob), a.id, {:approve, "session"})
      assert {:ok, _} = Task.await(first)
      assert [_] = tools_calls()

      assert {:ok, _} = Tools.call(ctx.ctx, "ext__echo", %{"text" => "a"})
      assert [] = tools_calls()

      assert {:ok, _} = Tools.call(ctx.ctx, "ext__echo", %{"text" => "b"})
      assert {:ok, _} = Tools.call(ctx.ctx, "ext__echo", %{"text" => "b"})
      assert [_, _] = tools_calls()
      assert [_] = tool_approvals()
    end

    test "whose first caller is gone runs once, for the retry", ctx do
      # Only the broadcast wakes a waiting call, so the first is killed while it waits and holds no connection.
      previous = Application.get_env(:bree, Bree.Approvals)
      Application.put_env(:bree, Bree.Approvals, poll_ms: 60_000)
      on_exit(fn -> Application.put_env(:bree, Bree.Approvals, previous) end)

      ask_rule!(ctx)
      first = call_async(ctx)
      a = pending!(ctx)

      wait_for(fn ->
        match?(
          [current_function: {Bree.Approvals, :wait, 1}, status: :waiting],
          Process.info(first.pid, [:current_function, :status])
        ) || nil
      end)

      Task.shutdown(first, :brutal_kill)

      retry = call_async(ctx)
      wait_for(fn -> List.first(events("tool.approval_joined")) end)
      {:ok, _} = Approvals.decide(Scope.new(ctx.org, ctx.bob), a.id, {:approve, "once"})
      assert {:ok, result} = Task.await(retry)
      assert List.last(texts(result)) == "hi"
      assert [_] = tools_calls()
      assert %Bree.Tools.Ask{run_status: "done"} = Repo.get(Bree.Tools.Ask, a.id)
    end

    test "whose run another caller claimed and never finished is told the outcome is unknown",
         ctx do
      Application.put_env(:bree, Bree.Tools.Approvals, run_wait_ms: 100)
      on_exit(fn -> Application.delete_env(:bree, Bree.Tools.Approvals) end)

      ask_rule!(ctx)
      call = call_async(ctx)
      a = pending!(ctx)
      Repo.update!(Ecto.Changeset.change(Repo.get!(Bree.Tools.Ask, a.id), run_status: "running"))
      {:ok, _} = Approvals.decide(Scope.new(ctx.org, ctx.bob), a.id, {:approve, "once"})

      assert {:error,
              "Your call of ext__echo was approved and an identical earlier call is running it" <>
                _} = Task.await(call)

      assert [] = tools_calls()
    end

    test "is the same call whatever the order of its arguments' keys", ctx do
      k1 =
        Bree.Tools.Approvals.call_key(ctx.ctx, "t", %{"a" => 1, "b" => %{"y" => 2, "x" => [3]}})

      k2 =
        Bree.Tools.Approvals.call_key(ctx.ctx, "t", %{"b" => %{"x" => [3], "y" => 2}, "a" => 1})

      assert k1 == k2

      refute k1 ==
               Bree.Tools.Approvals.call_key(ctx.ctx, "t", %{
                 "a" => 2,
                 "b" => %{"y" => 2, "x" => [3]}
               })

      refute k1 ==
               Bree.Tools.Approvals.call_key(%{ctx.ctx | principal: ctx.cat}, "t", %{
                 "a" => 1,
                 "b" => %{"y" => 2, "x" => [3]}
               })
    end
  end

  test "calls with different arguments are asked about separately", ctx do
    ask_rule!(ctx)
    one = call_async(ctx, %{"text" => "one"})
    a = pending!(ctx)
    two = call_async(ctx, %{"text" => "two"})

    b =
      wait_for(fn ->
        Repo.one(
          from x in Approval,
            where: x.kind == "tool_call" and x.status == "pending" and x.id != ^a.id
        )
      end)

    assert b.details["arguments"] == %{"text" => "two"}
    assert [] = events("tool.approval_joined")
    {:ok, _} = Approvals.decide(Scope.new(ctx.org, ctx.bob), a.id, {:approve, "once"})
    {:ok, _} = Approvals.decide(Scope.new(ctx.org, ctx.bob), b.id, {:approve, "once"})
    assert {:ok, r1} = Task.await(one)
    assert {:ok, r2} = Task.await(two)
    assert List.last(texts(r1)) == "one" and List.last(texts(r2)) == "two"
    assert [_, _] = tools_calls()
  end

  test "results kept for retries are dropped once no retry can attach", ctx do
    ask_rule!(ctx)
    call = call_async(ctx)
    a = pending!(ctx)
    {:ok, _} = Approvals.decide(Scope.new(ctx.org, ctx.bob), a.id, {:approve, "once"})
    assert {:ok, _} = Task.await(call)

    ask = Repo.get!(Bree.Tools.Ask, a.id)
    assert is_binary(ask.result)
    :ok = Bree.Tools.Approvals.forget_results()
    assert is_binary(Repo.reload(ask).result)

    Repo.update!(Ecto.Changeset.change(ask, finished_at: DateTime.add(DateTime.utc_now(), -900)))
    :ok = Bree.Tools.Approvals.forget_results()
    assert %{result: nil, run_status: "done"} = Repo.reload(ask)
  end

  defp assert_enqueued_close(a) do
    assert Repo.exists?(
             from j in Oban.Job,
               where:
                 j.worker == "Bree.Jobs.ApprovalClosed" and
                   fragment("?->>'approval_id'", j.args) == ^a.id
           )
  end
end
