defmodule Bree.NetworkRequestsTest do
  use Bree.DataCase, async: false

  import Mox
  alias Bree.{InstanceSecrets, Network, People, Repo, Scope, Slack}
  alias Bree.Agents.Agent
  alias Bree.Conversations.Message
  alias Bree.Approvals.Approval
  alias Bree.Network.{Request, Requests}
  alias Bree.Tools.Context
  alias Bree.Tools.Network.RequestNetworkAccess

  setup :set_mox_global

  @team "T0NET"

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
    Req.Test.set_req_test_to_shared()
    # Unlinked, so it outlives the test process until the agents' servers are gone.
    {:ok, runner} = Elixir.Agent.start(fn -> %{} end, name: Bree.FakeRunner)
    previous = Application.get_env(:bree, Bree.Runner)
    Application.put_env(:bree, Bree.Runner, impl: Bree.FakeRunner)
    test = self()

    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)
    stub(Bree.SubstrateMock, :suspend_actor, fn _, _, _ -> {:ok, %{}} end)

    stub(Bree.SubstrateMock, :put_egress_policy, fn _, sandbox, rules ->
      send(test, {:policy, sandbox, rules})
      {:ok, %{}}
    end)

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Bree.Agents.ServerSupervisor),
          do: DynamicSupervisor.terminate_child(Bree.Agents.ServerSupervisor, pid)

      Elixir.Agent.stop(runner)
      Application.put_env(:bree, Bree.Runner, previous)
    end)

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {ada_user, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    {bob_user, bob} = Bree.Fixtures.member!(org, "bob")
    {_, cat} = Bree.Fixtures.member!(org, "cat")
    repo = Bree.Fixtures.github!(org, ada)
    Repo.put_org(org.id)

    Repo.insert!(%Bree.Runtimes.Runtime{
      org_id: org.id,
      status: "ready",
      template: "sandbox-test",
      spec_digest: "test"
    })

    scope = Scope.new(org, ada)
    {:ok, _} = Bree.Secrets.put(scope, "anthropic", "anthropic_oauth_token", "sk-ant-oat-test")

    Repo.system(fn ->
      Repo.insert!(%Slack.App{
        app_id: "A1",
        client_id: "1.2",
        name: "Bree",
        created_by_id: ada_user.id
      })
    end)

    InstanceSecrets.put("slack.client_secret", "client-secret", nil)
    InstanceSecrets.put("slack.signing_secret", "signing-secret", nil)
    stub_slack()
    {:ok, connection} = Slack.install(scope, "code", "https://bree.test/slack/installed")

    for {user, subject} <- [{ada_user, "UADA"}, {bob_user, "UBOB"}],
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
        conversation_id: conv.id,
        kind: "task",
        harness: "claude-code",
        sandbox_name: "task-1",
        status: "ready"
      })

    front =
      Repo.insert!(%Agent{
        org_id: org.id,
        conversation_id: conv.id,
        kind: "front",
        harness: "claude-code",
        sandbox_name: "front-1",
        status: "ready"
      })

    task =
      Repo.insert!(%Bree.Tasks.Task{
        org_id: org.id,
        conversation_id: conv.id,
        agent_id: agent.id,
        requested_by_id: bob.id,
        repository_id: repo.id,
        ref: "refs/heads/main",
        commit: String.duplicate("c", 40),
        title: "Fix billing",
        intent: "Make the invoice page load",
        status: "working"
      })

    Repo.insert!(%Bree.Agents.Event{
      org_id: org.id,
      agent_id: agent.id,
      seq: 900,
      type: "acp",
      payload: %{
        "type" => "acp",
        "from" => "agent",
        "message" => %{
          "method" => "session/update",
          "params" => %{
            "update" => %{
              "sessionUpdate" => "agent_message_chunk",
              "content" => %{
                "type" => "text",
                "text" => "The client fetches rates from api.rates.example"
              }
            }
          }
        }
      }
    })

    flush_slack()

    %{
      org: org,
      ada: ada,
      bob: bob,
      cat: cat,
      scope: scope,
      repo: repo,
      agent: agent,
      front: front,
      task: task,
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
            %{ok: true, ts: "1.#{System.unique_integer([:positive])}"}

          _ ->
            %{ok: true}
        end

      Req.Test.json(conn, answer)
    end)
  end

  defp flush_slack do
    receive do
      {:slack, _, _} -> flush_slack()
    after
      0 -> :ok
    end
  end

  defp enable(ctx, extra \\ %{}) do
    {:ok, _} =
      Network.put_settings(ctx.scope, Map.merge(%{"requests" => %{"enabled" => true}}, extra))
  end

  defp ask(ctx, args \\ %{}) do
    Requests.create(
      ctx.ctx,
      Map.merge(
        %{"hosts" => ["api.rates.example.com"], "reason" => "The tests call the rates API"},
        args
      )
    )
  end

  defp pending(ctx),
    do:
      Repo.one!(
        from a in Approval,
          where:
            a.agent_id == ^ctx.agent.id and a.kind == "network_access" and a.status == "pending"
      )

  defp told(ctx, request) do
    Repo.get_by(Message, agent_id: ctx.agent.id, key: "network-request:" <> request.id)
  end

  defp dms do
    receive do
      {:slack, "chat.postMessage", %{"channel" => channel} = p} -> [{channel, p} | dms()]
    after
      100 -> []
    end
  end

  defp click(ctx, user, action_id) do
    payload = %{"user" => %{"id" => user}, "channel" => %{"id" => "D1"}}
    Bree.Approvals.Slack.click(ctx.connection, payload, %{"action_id" => action_id})
  end

  defp hostnames(rules), do: for(r <- rules, {_, %{hostnames: hs}} <- r, h <- hs, do: h)

  test "off by default: the tool isn't offered, and a call is refused", ctx do
    refute Bree.Tools.Tool.offered?(RequestNetworkAccess, ctx.ctx)
    assert {:error, "the organization doesn't let agents ask" <> _} = ask(ctx)

    enable(ctx)
    assert Bree.Tools.Tool.offered?(RequestNetworkAccess, ctx.ctx)
    # Task agents only, unless the owner says otherwise.
    refute Bree.Tools.Tool.offered?(RequestNetworkAccess, %{
             ctx.ctx
             | agent: ctx.front,
               repository: nil
           })

    enable(ctx, %{"requests" => %{"kinds" => ["task", "front"], "repositories" => ["acme/api"]}})
    # A front agent works in no repository, so a repository limit leaves it out.
    refute Bree.Tools.Tool.offered?(RequestNetworkAccess, %{
             ctx.ctx
             | agent: ctx.front,
               repository: nil
           })

    assert Bree.Tools.Tool.offered?(RequestNetworkAccess, ctx.ctx)

    assert Bree.Agents.Instructions.system_prompt(ctx.agent, ctx.repo, ctx.task) =~
             "request_network_access"
  end

  test "a request goes to owners with the hosts, the reason, the task and what the agent was doing",
       ctx do
    enable(ctx)
    Phoenix.PubSub.subscribe(Bree.PubSub, Bree.Activity.topic(ctx.org.id))

    assert {:ok, text} = ask(ctx)
    assert text =~ "Asked the organization's owners for api.rates.example.com (inspect, port 443)"

    r = pending(ctx)
    assert r.principal_id == ctx.bob.id and r.task_id == ctx.task.id
    assert r.context["task"]["title"] == "Fix billing"
    assert [line] = r.context["recent"]
    assert line =~ "api.rates.example"

    # Only owners: bob may not approve beyond the member ceiling, so he isn't asked.
    assert [{"UADA", dm}] = dms()
    [section, actions] = Jason.decode!(dm["blocks"])
    assert section["text"]["text"] =~ "`api.rates.example.com` (inspect, port 443)"
    assert section["text"]["text"] =~ "Bob's task “Fix billing” in acme/api"
    assert section["text"]["text"] =~ "The tests call the rates API"
    assert section["text"]["text"] =~ "fetches rates from api.rates.example"

    assert Enum.map(actions["elements"], & &1["action_id"]) == [
             "bree_approval:approve:task:" <> r.id,
             "bree_approval:approve:baseline:" <> r.id,
             "bree_approval:decline:" <> r.id
           ]

    assert_received {:activity,
                     %{kind: "network.requested", hosts: ["api.rates.example.com"], for: "Bob"}}

    assert [%{data: %{"reason" => "The tests call the rates API"}}] =
             Repo.all(from e in Bree.Audit.Event, where: e.action == "network.requested")

    # Asking again for the same thing doesn't make another request.
    assert {:ok, "You already asked" <> _} = ask(ctx)
  end

  test "an owner approves for the task in Slack: the policy changes and the agent is told", ctx do
    enable(ctx)
    {:ok, _} = ask(ctx)
    r = pending(ctx)
    flush_slack()

    :ok = click(ctx, "UADA", "bree_approval:approve:task:" <> r.id)

    assert %Approval{status: "approved", decision: "task"} = r = Repo.reload(r)
    assert r.decided_by_id == ctx.ada.id
    assert_receive {:policy, "task-1", rules}
    assert "api.rates.example.com" in hostnames(rules)

    assert told(ctx, r).body =~
             "Ada approved api.rates.example.com (inspect, port 443) for this task"

    assert_receive {:slack, "chat.postMessage",
                    %{"channel" => "D1", "text" => "Approved for this task" <> _}}

    {:ok, view} = Network.effective(ctx.agent)

    assert %{source: %{type: "grant", approved_by: "Ada"}} =
             Enum.find(view.rules, &(&1.source.type == "grant"))

    # Already allowed now, so there's nothing to ask for.
    assert {:error, "api.rates.example.com on port 443 is already allowed" <> _} = ask(ctx)
    assert {:error, {:not_pending, "approved"}} = Requests.decline(ctx.scope, r.id)
  end

  test "the person the agent acts for may approve within the member ceiling, for the task only",
       ctx do
    enable(ctx, %{"member_ceiling" => ["*.example.com"]})
    {:ok, text} = ask(ctx, %{"hosts" => ["rates.example.com"]})
    assert text =~ "the person you're working for or an owner"
    r = pending(ctx)

    # Bob is asked too, without the baseline button.
    bob_dm = dms() |> Enum.find(fn {c, _} -> c == "UBOB" end) |> elem(1)

    refute Jason.decode!(bob_dm["blocks"])
           |> List.last()
           |> Map.fetch!("elements")
           |> Enum.any?(&(&1["action_id"] =~ "baseline"))

    bob = Scope.new(ctx.org, ctx.bob)
    cat = Scope.new(ctx.org, ctx.cat)

    assert {:error, {:forbidden, "only an owner can add to the organization's baseline"}} =
             Requests.approve(bob, r.id, "baseline")

    assert {:error, {:forbidden, "only an owner, or the person" <> _}} =
             Requests.approve(cat, r.id)

    assert {:ok, %Request{approval: %Approval{status: "approved", decision: "task"}}} =
             Requests.approve(bob, r.id)
  end

  test "beyond the member ceiling, or broader than one domain, only an owner decides", ctx do
    enable(ctx, %{"member_ceiling" => ["*.example.com", "*"], "open" => true})
    bob = Scope.new(ctx.org, ctx.bob)

    {:ok, _} = ask(ctx, %{"hosts" => ["api.other.dev"]})
    r = pending(ctx)
    assert Requests.member_may_approve?(ctx.org.id, r)
    {:ok, _} = Requests.decline(bob, r.id)

    {:ok, _} = ask(ctx, %{"hosts" => ["*.com"], "reason" => "everything"})
    wide = pending(ctx)
    refute Requests.member_may_approve?(ctx.org.id, wide)

    assert {:error, {:forbidden, "*.com is beyond what members may approve" <> _}} =
             Requests.approve(bob, wide.id)

    # The person the agent acts for may still say no.
    assert {:ok, %Request{approval: %Approval{status: "declined"}}} =
             Requests.decline(bob, wide.id)
  end

  test "an owner can add the request to the baseline, for this kind of agent in this repository",
       ctx do
    enable(ctx)
    {:ok, _} = ask(ctx, %{"ports" => [8443], "mode" => "passthrough"})
    r = pending(ctx)

    assert {:ok,
            %Request{
              rule_id: rule_id,
              approval: %Approval{status: "approved", decision: "baseline"}
            }} =
             Requests.approve(ctx.scope, r.id, "baseline")

    assert %Network.Rule{
             hosts: ["api.rates.example.com"],
             ports: [8443],
             mode: "passthrough",
             kinds: ["task"],
             repositories: ["acme/api"]
           } =
             Repo.get!(Network.Rule, rule_id)

    assert_receive {:policy, "task-1", rules}

    assert Enum.any?(
             rules,
             &match?(
               %{tls_passthrough: %{hostnames: ["api.rates.example.com"], ports: [8443]}},
               &1
             )
           )

    assert told(ctx, Repo.reload(r)).body =~ "for every task agent in acme/api"
  end

  test "a decline and an expiry tell the agent, and nothing opens", ctx do
    enable(ctx)
    {:ok, _} = ask(ctx)
    r = pending(ctx)
    flush_slack()

    :ok = click(ctx, "UBOB", "bree_approval:decline:" <> r.id)
    assert %Approval{status: "declined"} = Repo.reload(r)
    assert told(ctx, r).body =~ "Bob declined api.rates.example.com"
    refute_received {:policy, "task-1", _}

    {:ok, _} = ask(ctx, %{"hosts" => ["cdn.example.com"]})
    late = pending(ctx)
    Repo.update!(Ecto.Changeset.change(late, expires_at: DateTime.add(DateTime.utc_now(), -1)))
    assert {:error, {:not_pending, "expired"}} = Requests.approve(ctx.scope, late.id)

    :ok = Requests.expire_due()
    assert %Approval{status: "expired"} = Repo.reload(late)
    assert told(ctx, late).body =~ "Nobody decided on cdn.example.com"
    assert [_] = Repo.all(from e in Bree.Audit.Event, where: e.action == "network.expired")
  end

  test "requests are limited per agent", ctx do
    enable(ctx)

    for i <- 1..3, do: {:ok, _} = ask(ctx, %{"hosts" => ["h#{i}.example.com"]})

    assert {:error, "you have 3 requests waiting already" <> _} =
             ask(ctx, %{"hosts" => ["h4.example.com"]})

    for r <- Repo.all(from a in Approval, where: a.status == "pending"),
        do: {:ok, _} = Requests.decline(ctx.scope, r.id)

    for i <- 4..5, do: {:ok, _} = ask(ctx, %{"hosts" => ["h#{i}.example.com"]})

    assert {:error, "you've asked 5 times in the last hour" <> _} =
             ask(ctx, %{"hosts" => ["h6.example.com"]})
  end

  test "requests are validated, and agents and unlinked people can't decide", ctx do
    enable(ctx)
    assert {:error, "say why you need it" <> _} = ask(ctx, %{"reason" => " "})
    assert {:error, _} = ask(ctx, %{"hosts" => ["kubernetes.default.svc"]})
    assert {:error, _} = ask(ctx, %{"hosts" => ["10.0.0.1"]})

    assert {:error, "api.anthropic.com is one of Bree's own" <> _} =
             ask(ctx, %{"hosts" => ["api.anthropic.com"]})

    assert {:error, "nobody is directing" <> _} =
             Requests.create(%{ctx.ctx | principal: nil}, %{
               "hosts" => ["a.example.com"],
               "reason" => "x"
             })

    {:ok, _} = ask(ctx)
    r = pending(ctx)

    bree =
      Repo.insert!(%Bree.Accounts.Principal{
        org_id: ctx.org.id,
        kind: "bree",
        handle: "bree",
        name: "Bree"
      })

    assert {:error, :forbidden} = Requests.approve(Scope.new(ctx.org, bree), r.id)

    flush_slack()
    :ok = click(ctx, "UNOBODY", "bree_approval:approve:task:" <> r.id)
    assert_receive {:slack, "chat.postMessage", %{"text" => "Link your Slack account" <> _}}
    assert %Approval{status: "pending"} = Repo.reload(r)
  end

  test "cancelling the task ends its pending requests", ctx do
    enable(ctx)
    {:ok, _} = ask(ctx)
    r = pending(ctx)
    task = ctx.task |> Ecto.Changeset.change(status: "cancelled") |> Repo.update!()
    Requests.task_ended(task)
    assert %Approval{status: "ended"} = Repo.reload(r)
    assert {:error, {:not_pending, "ended"}} = Requests.approve(ctx.scope, r.id)
  end

  test "an expiring task ends its pending requests", ctx do
    enable(ctx)
    {:ok, _} = ask(ctx)
    r = pending(ctx)
    old = DateTime.add(DateTime.utc_now(), -20, :day)

    task =
      ctx.task |> Ecto.Changeset.change(status: "idle", last_active_at: old) |> Repo.update!()

    Repo.get_by(Bree.Accounts.Principal, org_id: task.org_id, kind: "bree") ||
      Repo.insert!(%Bree.Accounts.Principal{
        org_id: task.org_id,
        kind: "bree",
        handle: "bree",
        name: "Bree"
      })

    assert {:ok, {:expired, _}} = Bree.Tasks.expire(task, "inactive")
    assert %Approval{status: "ended"} = Repo.reload(r)
  end

  test "a request is an approval: listed and decided like every other, its messages edited after",
       ctx do
    enable(ctx)
    {:ok, _} = ask(ctx)
    r = pending(ctx)

    assert [%Approval{kind: "network_access", id: id}] = Bree.Approvals.list(ctx.scope)
    assert id == r.id
    view = Bree.Approvals.view(r, ctx.ada)
    assert view.options == ["task", "baseline"] and view.title =~ "api.rates.example.com"
    assert Bree.Approvals.view(r, ctx.bob).options == []
    assert Bree.Approvals.view(r, ctx.bob).may_decide

    assert [%Bree.Approvals.Message{}] =
             Repo.all(from m in Bree.Approvals.Message, where: m.approval_id == ^r.id)

    assert {:ok, %Approval{status: "approved", decision: "task"}} =
             Bree.Approvals.decide(ctx.scope, r.id, {:approve, nil})

    [job] =
      Repo.all(from j in Oban.Job, where: j.worker == "Bree.Jobs.ApprovalClosed")

    assert :ok = Bree.Jobs.ApprovalClosed.perform(job)
    assert_receive {:slack, "chat.update", %{"text" => text}}
    assert text =~ "Approved by *Ada*"
  end
end
