defmodule Bree.ToolPolicyTest do
  use Bree.DataCase, async: true

  alias Bree.{Repo, Scope, Tools}
  alias Bree.Agents.Agent
  alias Bree.Tools.{Context, Policy}

  setup do
    n = System.unique_integer([:positive])

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme-#{n}", atespace: "acme-#{n}"})

    {_, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    {_, bob} = Bree.Fixtures.member!(org, "bob")
    Repo.put_org(org.id)
    repo = Bree.Fixtures.github!(org, ada)
    conv = Repo.insert!(%Bree.Conversations.Conversation{org_id: org.id, created_by_id: bob.id})

    front =
      Repo.insert!(%Agent{
        org_id: org.id,
        conversation_id: conv.id,
        kind: "front",
        harness: "claude-code",
        sandbox_name: "front-#{n}",
        status: "ready"
      })

    %{
      org: org,
      ada: ada,
      bob: bob,
      repo: repo,
      conv: conv,
      owner: Scope.new(org, ada),
      member: Scope.new(org, bob),
      ctx: %Context{agent: front, org: org, principal: bob}
    }
  end

  defp facts(overrides \\ %{}),
    do:
      Map.merge(
        %{
          kind: "task",
          repository: "acme/api",
          environment: "web",
          role: "member",
          extension: false,
          surface: "slack"
        },
        overrides
      )

  defp rule!(ctx, attrs) do
    {:ok, rule} = Policy.add_rule(ctx.owner, attrs)
    rule
  end

  defp outcome(ctx, tool, f \\ facts()),
    do: Policy.decide(Policy.load(ctx.org.id), tool, f).outcome

  test "with nothing configured, every tool is allowed", ctx do
    assert %{outcome: "allow", rule: nil, why: "the organization's switch allows every tool"} =
             Policy.decide(Policy.load(ctx.org.id), "whoami", facts())

    assert :ok = Policy.check(ctx.ctx, "front_only", %{})
  end

  test "the organization's switch: none, or only a listed set", ctx do
    {:ok, _} = Policy.put_settings(ctx.owner, %{"mode" => "none"})
    assert outcome(ctx, "whoami") == "deny"

    {:ok, _} =
      Policy.put_settings(ctx.owner, %{"mode" => "listed", "allowed" => ["whoami", "linear__*"]})

    assert outcome(ctx, "whoami") == "allow"
    assert outcome(ctx, "linear__create_issue") == "allow"
    assert outcome(ctx, "start_task") == "deny"

    assert {:error, {:invalid, _}} = Policy.put_settings(ctx.owner, %{"mode" => "some"})
    assert {:error, {:invalid, _}} = Policy.put_settings(ctx.owner, %{"allowed" => ["a b"]})
    assert {:error, :not_an_owner} = Policy.put_settings(ctx.member, %{"mode" => "none"})

    assert [_, _] =
             Repo.all(
               from e in Bree.Audit.Event, where: e.action == "tool_policy.settings_changed"
             )
  end

  test "a server's switch decides its tools unless it inherits", ctx do
    server!(ctx, "linear")
    {:ok, _} = Policy.put_settings(ctx.owner, %{"mode" => "none"})
    assert outcome(ctx, "linear__create_issue") == "deny"

    {:ok, _} =
      Policy.put_server(ctx.owner, "linear", %{"mode" => "listed", "allowed" => ["create_issue"]})

    assert outcome(ctx, "linear__create_issue") == "allow"
    assert outcome(ctx, "linear__delete_issue") == "deny"
    # Another tool with the same prefix that isn't the server's follows the organization.
    assert outcome(ctx, "whoami") == "deny"

    {:ok, _} = Policy.put_settings(ctx.owner, %{"mode" => "all"})
    {:ok, _} = Policy.put_server(ctx.owner, "linear", %{"mode" => "none"})
    assert outcome(ctx, "linear__create_issue") == "deny"
    assert outcome(ctx, "whoami") == "allow"

    {:ok, _} = Policy.put_server(ctx.owner, "linear", %{"mode" => "inherit"})
    assert outcome(ctx, "linear__create_issue") == "allow"

    assert {:error, :not_found} = Policy.put_server(ctx.owner, "nope", %{"mode" => "none"})
  end

  test "a matching rule decides before the switch", ctx do
    {:ok, _} = Policy.put_settings(ctx.owner, %{"mode" => "none"})
    rule!(ctx, %{"tool" => "linear__*", "outcome" => "allow", "repositories" => ["acme/api"]})
    assert outcome(ctx, "linear__create_issue") == "allow"
    assert outcome(ctx, "linear__create_issue", facts(%{repository: "acme/web"})) == "deny"
    assert outcome(ctx, "linear__create_issue", facts(%{repository: nil})) == "deny"
  end

  test "the most specific rule wins: the tool pattern first, then the conditions", ctx do
    rule!(ctx, %{"tool" => "*", "outcome" => "deny", "kinds" => ["task"], "roles" => ["member"]})
    rule!(ctx, %{"tool" => "linear__*", "outcome" => "ask"})
    rule!(ctx, %{"tool" => "linear__create_issue", "outcome" => "allow"})

    assert outcome(ctx, "linear__create_issue") == "allow"
    assert outcome(ctx, "linear__delete_issue") == "ask"
    assert outcome(ctx, "whoami") == "deny"

    rule!(ctx, %{
      "tool" => "linear__create_issue",
      "outcome" => "deny",
      "surfaces" => ["slack"]
    })

    assert outcome(ctx, "linear__create_issue") == "deny"
    assert outcome(ctx, "linear__create_issue", facts(%{surface: "api"})) == "allow"
  end

  test "on a tie, deny beats ask beats allow", ctx do
    rule!(ctx, %{"tool" => "linear__*", "outcome" => "allow", "kinds" => ["task"]})
    rule!(ctx, %{"tool" => "linear__*", "outcome" => "ask", "roles" => ["member"]})

    assert %{outcome: "ask", approvers: "person", timeout_seconds: 600} =
             Policy.decide(Policy.load(ctx.org.id), "linear__x", facts())

    rule!(ctx, %{"tool" => "linear__*", "outcome" => "deny", "surfaces" => ["slack"]})
    assert outcome(ctx, "linear__x") == "deny"
    # Without the deny's condition, the ask still beats the allow.
    assert outcome(ctx, "linear__x", facts(%{surface: "api"})) == "ask"
  end

  test "conditions on each part of the context", ctx do
    tool = "linear__x"

    for {attrs, yes, no} <- [
          {%{"kinds" => ["front"]}, %{kind: "front"}, %{kind: "task"}},
          {%{"environments" => ["web"]}, %{environment: "web"}, %{environment: "ci"}},
          {%{"roles" => ["owner"]}, %{role: "owner"}, %{role: "member"}},
          {%{"roles" => ["member"]}, %{role: "member"}, %{role: nil}},
          {%{"extension" => true}, %{extension: true}, %{extension: false}},
          {%{"extension" => false}, %{extension: false}, %{extension: true}},
          {%{"surfaces" => ["api"]}, %{surface: "api"}, %{surface: nil}},
          {%{"repositories" => ["acme/api"]}, %{repository: "acme/api"}, %{repository: nil}}
        ] do
      rule = rule!(ctx, Map.merge(%{"tool" => tool, "outcome" => "deny"}, attrs))
      assert outcome(ctx, tool, facts(yes)) == "deny", inspect(attrs)
      assert outcome(ctx, tool, facts(no)) == "allow", inspect(attrs)
      {:ok, _} = Policy.remove_rule(ctx.owner, rule.id)
    end
  end

  test "ask rules say who decides and how long a call waits", ctx do
    rule =
      rule!(ctx, %{
        "tool" => "linear__x",
        "outcome" => "ask",
        "approvers" => "owners",
        "timeout_seconds" => 120
      })

    assert %{outcome: "ask", approvers: "owners", timeout_seconds: 120, rule: %{id: id}} =
             Policy.decide(Policy.load(ctx.org.id), "linear__x", facts())

    assert id == rule.id
    assert {:ask, _} = Policy.check(ctx.ctx, "linear__x", %{})
  end

  test "rules are validated, and only owners change them", ctx do
    for {attrs, message} <- [
          {%{"outcome" => "allow"}, "name the tool"},
          {%{"tool" => "a b", "outcome" => "allow"}, "tool is"},
          {%{"tool" => "x", "outcome" => "maybe"}, "outcome is"},
          {%{"tool" => "x", "outcome" => "allow", "kinds" => ["robot"]}, "kinds are"},
          {%{"tool" => "x", "outcome" => "allow", "surfaces" => ["email"]}, "surfaces are"},
          {%{"tool" => "x", "outcome" => "allow", "roles" => ["admin"]}, "roles are"},
          {%{"tool" => "x", "outcome" => "allow", "extension" => "yes"}, "extension is"},
          {%{"tool" => "x", "outcome" => "allow", "approvers" => "owners"}, "for ask rules"},
          {%{"tool" => "x", "outcome" => "ask", "approvers" => "anyone"}, "approvers is"},
          {%{"tool" => "x", "outcome" => "ask", "timeout_seconds" => 5}, "timeout_seconds"}
        ] do
      assert {:error, {:invalid, m}} = Policy.add_rule(ctx.owner, attrs)
      assert m =~ message
    end

    assert {:error, {:unknown_repository, "acme/nope"}} =
             Policy.add_rule(ctx.owner, %{
               "tool" => "x",
               "outcome" => "allow",
               "repositories" => ["acme/nope"]
             })

    assert {:error, :not_an_owner} =
             Policy.add_rule(ctx.member, %{"tool" => "x", "outcome" => "allow"})

    assert {:error, :not_found} = Policy.remove_rule(ctx.owner, Ecto.UUID.generate())
  end

  test "changes are audited and on the activity feed", ctx do
    Phoenix.PubSub.subscribe(Bree.PubSub, Bree.Activity.topic(ctx.org.id))
    rule = rule!(ctx, %{"tool" => "linear__*", "outcome" => "ask", "kinds" => ["task"]})
    {:ok, _} = Policy.remove_rule(ctx.owner, rule.id)

    assert_receive {:activity,
                    %{kind: "tools.policy_changed", change: "rule_added", summary: summary}}

    assert summary == "added: ask linear__* for kinds task"
    assert_receive {:activity, %{kind: "tools.policy_changed", change: "rule_removed"}}

    assert ["tool_policy.rule_added", "tool_policy.rule_removed"] =
             Repo.all(
               from e in Bree.Audit.Event,
                 where: like(e.action, "tool_policy.%"),
                 order_by: e.inserted_at,
                 select: e.action
             )
  end

  test "it governs Bree's own tools: a denied tool isn't listed and its call is refused and audited",
       ctx do
    assert "front_only" in Enum.map(Tools.list(ctx.ctx), &Tools.spec(&1).name)
    rule!(ctx, %{"tool" => "front_only", "outcome" => "deny", "roles" => ["member"]})

    refute "front_only" in Enum.map(Tools.list(ctx.ctx), &Tools.spec(&1).name)

    assert {:error, "the organization's tool policy doesn't allow front_only here: rule " <> _} =
             Tools.call(ctx.ctx, "front_only", %{"title" => "x"})

    assert [%{outcome: "denied", data: %{"policy" => "deny", "tool" => "front_only"}}] =
             Repo.all(from e in Bree.Audit.Event, where: e.action == "tool.call")

    # The owner isn't a member, so the rule doesn't apply to work done for them.
    assert {:ok, "got x"} =
             Tools.call(%{ctx.ctx | principal: ctx.ada}, "front_only", %{"title" => "x"})
  end

  test "the facts come from the agent, its task and where its conversation is", ctx do
    assert %{kind: "front", role: "member", surface: "api", extension: false, environment: nil} =
             Policy.facts(ctx.ctx)

    connection =
      Repo.insert!(%Bree.Slack.Connection{
        org_id: ctx.org.id,
        team_id: "T#{System.unique_integer([:positive])}",
        team_name: "Acme",
        app_id: "A1",
        bot_user_id: "UBREE",
        status: "active",
        keyring: "test",
        bot_token: "x",
        installed_by_id: ctx.ada.id
      })

    Repo.insert!(%Bree.Slack.Thread{
      org_id: ctx.org.id,
      connection_id: connection.id,
      conversation_id: ctx.conv.id,
      channel: "C1",
      channel_type: "channel",
      thread_ts: "1.1"
    })

    assert %{surface: "slack"} = Policy.facts(ctx.ctx)
    assert %{role: nil} = Policy.facts(%{ctx.ctx | principal: nil})

    task_agent =
      Repo.insert!(%Agent{
        org_id: ctx.org.id,
        kind: "task",
        harness: "claude-code",
        sandbox_name: "task-#{System.unique_integer([:positive])}",
        status: "ready"
      })

    Repo.insert!(%Bree.Tasks.Task{
      org_id: ctx.org.id,
      conversation_id: ctx.conv.id,
      agent_id: task_agent.id,
      requested_by_id: ctx.bob.id,
      repository_id: ctx.repo.id,
      environment: "web",
      ref: "refs/heads/main",
      commit: String.duplicate("c", 40),
      title: "t",
      intent: "i",
      status: "working"
    })

    assert %{kind: "task", repository: "acme/api", environment: "web", surface: "slack"} =
             Policy.facts(%{ctx.ctx | agent: task_agent, repository: ctx.repo})
  end

  test "explain says how a call would be decided", ctx do
    rule!(ctx, %{"tool" => "linear__*", "outcome" => "ask", "kinds" => ["task"]})

    assert {:ok, %{outcome: "ask", why: "rule " <> _}} =
             Policy.explain(ctx.member, %{"tool" => "linear__x", "kind" => "task"})

    assert {:ok, %{outcome: "allow"}} =
             Policy.explain(ctx.member, %{"tool" => "linear__x", "kind" => "front"})

    assert {:error, {:invalid, _}} = Policy.explain(ctx.member, %{"tool" => "x", "kind" => "z"})
  end

  defp server!(ctx, name) do
    Repo.insert!(%Bree.MCP.Server{
      org_id: ctx.org.id,
      name: name,
      url: "https://mcp.example.com/mcp",
      auth: "none",
      kinds: ["front", "task"],
      created_by_id: ctx.ada.id
    })
  end
end
