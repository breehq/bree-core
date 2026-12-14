defmodule Bree.AgentSecretsTest do
  use Bree.DataCase, async: false

  import Mox
  alias Bree.{Credentials, Fixtures, Models, Repo, Scope, Secrets}
  alias Bree.Agents.{Agent, Provisioner}

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    {:ok, org} =
      Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "bree-acme"})

    {_, owner} = Fixtures.member!(org, "ada", "owner")
    repo = Fixtures.github!(org, owner)
    scope = Scope.new(org, owner)

    Repo.with_org(org.id, fn ->
      {:ok, _} = Secrets.set(scope, "anthropic", "sk-ant-api03-live", nil)

      conv =
        Repo.insert!(%Bree.Conversations.Conversation{org_id: org.id, created_by_id: owner.id})

      agent = fn kind, sandbox ->
        Repo.insert!(%Agent{
          org_id: org.id,
          conversation_id: conv.id,
          kind: kind,
          harness: "claude-code",
          sandbox_name: sandbox,
          status: "ready"
        })
      end

      task_agent = agent.("task", "task-1")
      front = agent.("front", "front-1")

      Repo.insert!(%Bree.Tasks.Task{
        org_id: org.id,
        conversation_id: conv.id,
        agent_id: task_agent.id,
        requested_by_id: owner.id,
        repository_id: repo.id,
        ref: "refs/heads/main",
        commit: String.duplicate("c", 40),
        title: "t",
        intent: "i",
        status: "working"
      })

      %{org: org, scope: scope, task_agent: task_agent, front: front}
    end)
  end

  defp sandbox(name), do: "spiffe://substrate-actor.local/actor/bree-acme/#{name}"

  defp grant(ctx, name, for_, extra \\ %{}) do
    stub(Bree.SubstrateMock, :put_egress_policy, fn _, _, _ -> {:ok, %{}} end)

    Repo.with_org(ctx.org.id, fn ->
      Secrets.set(
        ctx.scope,
        name,
        "tok-#{name}",
        Map.merge(
          %{
            "egress" => %{
              "hosts" => ["api.linear.app"],
              "header" => "Authorization",
              "for" => for_
            }
          },
          extra
        ),
        grant: true
      )
    end)
  end

  test "an agent resolves a secret granted to agents where it works, and nothing else", ctx do
    {:ok, _} = grant(ctx, "linear", ["agents"], %{"repositories" => ["acme/api"]})
    uri = Models.credential_uri(ctx.org.id, "linear")

    assert {:ok, "tok-linear"} = Credentials.resolve(uri, sandbox("task-1"))
    assert {:error, :forbidden} = Credentials.resolve(uri, sandbox("front-1"))

    {:ok, _} = grant(ctx, "linear", ["builds"])
    assert {:error, :forbidden} = Credentials.resolve(uri, sandbox("task-1"))

    {:ok, _} = grant(ctx, "linear", ["agents", "builds"])
    assert {:ok, "tok-linear"} = Credentials.resolve(uri, sandbox("front-1"))

    assert {:ok, "sk-ant-api03-live"} =
             Credentials.resolve(
               Models.credential_uri(ctx.org.id, "anthropic"),
               sandbox("front-1")
             )
  end

  test "agents' egress policies carry their granted hosts, and change with the grant", ctx do
    test = self()

    {:ok, _} = grant(ctx, "linear", ["agents"], %{"repositories" => ["acme/api"]})

    Repo.with_org(ctx.org.id, fn ->
      repo = Provisioner.repository(ctx.task_agent)
      {:ok, _, rules} = Provisioner.rules(ctx.task_agent, repo)

      assert %{
               https: %{
                 hostnames: ["api.linear.app"],
                 effects: %{replace_headers: [%{header: "Authorization", credential_uri: uri}]}
               }
             } = List.last(rules)

      assert uri == Models.credential_uri(ctx.org.id, "linear")

      {:ok, _, front_rules} = Provisioner.rules(ctx.front, nil)
      refute Enum.any?(front_rules, &match?(%{https: %{hostnames: ["api.linear.app"]}}, &1))
    end)

    stub(Bree.SubstrateMock, :put_egress_policy, fn "bree-acme", sandbox, rules ->
      send(test, {:policy, sandbox, rules})
      {:ok, %{}}
    end)

    Repo.with_org(ctx.org.id, fn -> {:ok, _} = Secrets.remove(ctx.scope, "linear") end)

    assert_received {:policy, "task-1", rules}
    assert_received {:policy, "front-1", _}
    refute Enum.any?(rules, &match?(%{https: %{hostnames: ["api.linear.app"]}}, &1))
  end

  test "an agent's instructions name the hosts it has credentials for, and the header to send",
       ctx do
    {:ok, _} = grant(ctx, "linear", ["agents"], %{"repositories" => ["acme/api"]})

    Repo.with_org(ctx.org.id, fn ->
      repo = Provisioner.repository(ctx.task_agent)
      task = Repo.get_by!(Bree.Tasks.Task, agent_id: ctx.task_agent.id)
      prompt = Bree.Agents.Instructions.system_prompt(ctx.task_agent, repo, task)
      assert prompt =~ "api.linear.app: send `Authorization: placeholder`"
      refute Bree.Agents.Instructions.system_prompt(ctx.front) =~ "api.linear.app"
    end)
  end

  test "two secrets can't give agents a credential for the same host", ctx do
    {:ok, _} = grant(ctx, "linear", ["agents"])

    assert {:error, {:invalid_grant, "linear already gives agents" <> _}} =
             grant(ctx, "linear2", ["agents"])

    assert {:ok, _} = grant(ctx, "linear2", ["builds"])
  end
end
