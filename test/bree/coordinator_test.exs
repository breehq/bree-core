defmodule Bree.CoordinatorTest do
  use Bree.DataCase, async: false

  import Mox
  alias Bree.{Accounts, Agents, Conversations, Repo, Scope, Tasks}
  alias Bree.Agents.{Agent, Turn}
  alias Bree.Conversations.Message
  alias Bree.Tools.Tasks.{StartTask, TaskEvents, TaskStatus}

  setup :set_mox_global

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
    start_supervised!(Bree.FakeRunner)
    previous = Application.get_env(:bree, Bree.Runner)
    Application.put_env(:bree, Bree.Runner, impl: Bree.FakeRunner)
    on_exit(fn -> Application.put_env(:bree, Bree.Runner, previous) end)

    test = self()
    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)

    stub(Bree.SubstrateMock, :put_egress_policy, fn _, name, rules ->
      send(test, {:egress, name, rules})
      {:ok, %{}}
    end)

    stub(Bree.SubstrateMock, :suspend_actor, fn _, name, :async ->
      send(test, {:suspended, name})
      {:ok, %{}}
    end)

    {:ok, org} = Accounts.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})
    Repo.put_org(org.id)
    {:ok, ada} = Accounts.create_principal(org, %{kind: "human", handle: "ada", name: "Ada"})
    {:ok, bob} = Accounts.create_principal(org, %{kind: "human", handle: "bob", name: "Bob"})

    Repo.insert!(%Bree.Runtimes.Runtime{
      org_id: org.id,
      status: "ready",
      template: "sandbox-test",
      spec_digest: "test"
    })

    Repo.insert!(%Bree.Environments.Environment{
      org_id: org.id,
      name: "default",
      status: "ready",
      template: "sandbox-test",
      spec_digest: "test"
    })

    scope = Scope.new(org, ada)
    {:ok, _} = Bree.Secrets.put(scope, "anthropic", "anthropic_oauth_token", "sk-ant-oat-test")
    %{org: org, ada: ada, bob: bob, scope: scope}
  end

  test "a conversation's front agent answers, delegates, and hears back from its task", ctx do
    {:ok, conv} = Conversations.create(ctx.scope, %{title: "Release"})
    front = conv.front_agent
    assert_receive {:egress, name, rules}, 1_000
    assert name == front.actor_name
    uri = "ate-secret://bree.bot/#{ctx.org.id}/anthropic"

    assert [
             %{
               https: %{
                 hostnames: ["api.anthropic.com"],
                 effects: %{
                   replace_headers: [
                     %{header: "Authorization", prefix: "Bearer ", credential_uri: ^uri}
                   ]
                 }
               }
             },
             %{http: %{hostnames: ["core.test.svc"], ports: [80]}}
           ] = rules

    {:ok, %{turn: t1}} = Conversations.say(ctx.scope, conv, "hello")
    assert_turn(t1, "completed")
    assert Agents.turn_text(t1.id) == "echo: From Ada:\n\nhello"

    assert %{
             system_prompt: "You are Bree" <> _,
             mcp_servers: [%{name: "bree"}],
             model_credential: "anthropic_oauth_token"
           } =
             Bree.FakeRunner.sessions()[front.actor_name]

    tool_ctx = %Bree.Tools.Context{agent: Repo.reload(front), org: ctx.org, principal: ctx.ada}

    assert {:error, "no turn is running" <> _} =
             StartTask.call(%{tool_ctx | principal: nil}, %{"title" => "x", "instructions" => "y"})

    {:ok, %{task_id: task_id}} =
      StartTask.call(tool_ctx, %{"title" => "Bump deps", "instructions" => "Update mix deps"})

    {:ok, task} = Tasks.get(ctx.org.id, task_id)

    task_agent = Tasks.agent!(task)
    # A task without a repository reaches the model and the tool gateway, not the git gateway.
    assert_receive {:egress, n,
                    [
                      %{https: %{hostnames: ["api.anthropic.com"]}},
                      %{http: %{hostnames: ["core.test.svc"]}}
                    ]},
                   1_000

    assert n == task_agent.actor_name

    relay = wait_for_message(front, "core", 1)
    assert relay.body =~ ~s(Task "Bump deps")
    assert relay.body =~ "echo: From the front agent, on behalf of Ada:\n\nUpdate mix deps"
    assert relay.principal_id == ctx.ada.id
    assert Repo.reload(task).status == "idle"

    {:ok, _} = Tasks.message(Repo.reload(task), ctx.bob, "use the latest Phoenix", "human")
    relay2 = wait_for_message(front, "core", 2)
    assert relay2.body =~ "Bob messaged the task directly"
    assert relay2.principal_id == ctx.bob.id

    wait_until(fn ->
      Repo.aggregate(
        from(t in Turn, where: t.agent_id == ^front.id and t.status == "completed"),
        :count
      ) == 3
    end)

    assert_receive {:suspended, ^n}, 2_000
    assert Tasks.status(Repo.reload(task)).turns == 2
    assert Enum.any?(Tasks.progress(task).lines, &String.starts_with?(&1, "says: echo: From Bob"))

    {:ok, other} = Conversations.create(ctx.scope)
    other_ctx = %{tool_ctx | agent: other.front_agent}
    assert {:error, "no task " <> _} = TaskStatus.call(other_ctx, %{"task_id" => task.id})
    assert {:ok, %{tasks: [%{title: "Bump deps"}]}} = TaskStatus.call(tool_ctx, %{})

    assert {:ok, %{events: [_ | _], cursor: cursor}} =
             TaskEvents.call(tool_ctx, %{"task_id" => task.id})

    assert {:ok, %{events: []}} =
             TaskEvents.call(tool_ctx, %{"task_id" => task.id, "cursor" => cursor})

    stop_servers()
  end

  @tag :capture_log
  test "a sandbox that can't be set up fails its turns loudly", ctx do
    stub(Bree.SubstrateMock, :create_actor, fn _, _, _ ->
      {:error, %Bree.Substrate.Error{status: 14, code: :unavailable, message: "no route"}}
    end)

    {:ok, conv} = Conversations.create(ctx.scope)
    {:ok, %{turn: turn}} = Conversations.say(ctx.scope, conv, "hello")
    turn = assert_turn(turn, "failed")
    assert turn.error =~ "could not be set up: no route"
    assert %Agent{status: "failed"} = Repo.reload(conv.front_agent)
    stop_servers()
  end

  test "a sandbox the router can't reach yet is waited for", ctx do
    previous = Application.get_env(:bree, Bree.Agents.Server)

    Application.put_env(
      :bree,
      Bree.Agents.Server,
      Keyword.put(previous, :provision_wait_ms, 10_000)
    )

    on_exit(fn -> Application.put_env(:bree, Bree.Agents.Server, previous) end)

    Bree.FakeRunner.unreachable(2)
    {:ok, conv} = Conversations.create(ctx.scope)
    {:ok, %{turn: turn}} = Conversations.say(ctx.scope, conv, "hello")
    assert_turn(turn, "completed")
    stop_servers()
  end

  @tag :capture_log
  test "a turn waits while its agent can't wake", ctx do
    previous = Application.get_env(:bree, Bree.Agents.Server)

    Application.put_env(
      :bree,
      Bree.Agents.Server,
      Keyword.put(previous, :provision_wait_ms, 10_000)
    )

    on_exit(fn -> Application.put_env(:bree, Bree.Agents.Server, previous) end)

    {:ok, conv} = Conversations.create(ctx.scope)
    {:ok, %{turn: t1}} = Conversations.say(ctx.scope, conv, "hello")
    assert_turn(t1, "completed")

    Bree.FakeRunner.unreachable(2)
    {:ok, %{turn: t2}} = Conversations.say(ctx.scope, conv, "again")
    wait_until(fn -> Repo.reload(t2).status == "completed" end, 600)
    stop_servers()
  end

  @tag :capture_log
  test "a task whose sandbox can't be set up fails, and the front agent hears", ctx do
    stub(Bree.SubstrateMock, :create_actor, fn
      _, "t-" <> _, _ -> {:error, Bree.Substrate.Error.new(:unavailable, "no workers")}
      _, name, _ -> {:ok, %{name: name}}
    end)

    {:ok, conv} = Conversations.create(ctx.scope)
    front = Repo.reload(conv.front_agent)
    {:ok, %{turn: t}} = Conversations.say(ctx.scope, conv, "hi")
    assert_turn(t, "completed")

    tool_ctx = %Bree.Tools.Context{agent: front, org: ctx.org, principal: ctx.ada}

    {:ok, %{task_id: id}} =
      StartTask.call(tool_ctx, %{"title" => "Doomed", "instructions" => "x"})

    relay = wait_for_message(front, "core", 1)
    assert relay.body =~ ~s(Task "Doomed")
    assert relay.body =~ "could not be set up: no workers"
    {:ok, task} = Tasks.get(ctx.org.id, id)
    assert task.status == "failed"
    stop_servers()
  end

  test "a task's workspace starts from its environment's template; front agents from the runtime's",
       ctx do
    Repo.insert!(%Bree.Environments.Environment{
      org_id: ctx.org.id,
      name: "api",
      status: "ready",
      template: "sandbox-api",
      spec_digest: "test"
    })

    test = self()

    stub(Bree.SubstrateMock, :create_actor, fn _, name, template ->
      send(test, {:created, name, template})
      {:ok, %{name: name}}
    end)

    {:ok, conv} = Conversations.create(ctx.scope)
    front = Repo.reload(conv.front_agent)
    {:ok, %{turn: t}} = Conversations.say(ctx.scope, conv, "hi")
    assert_turn(t, "completed")
    front_actor = front.actor_name
    assert_received {:created, ^front_actor, "sandbox-test"}

    tool_ctx = %Bree.Tools.Context{agent: front, org: ctx.org, principal: ctx.ada}

    assert {:error, "the organization has several environments (api, default); name one"} =
             StartTask.call(tool_ctx, %{"title" => "x", "instructions" => "y"})

    {:ok, %{task_id: id}} =
      StartTask.call(tool_ctx, %{
        "title" => "API work",
        "instructions" => "y",
        "environment" => "api"
      })

    {:ok, task} = Tasks.get(ctx.org.id, id)
    task_actor = Tasks.agent!(task).actor_name
    assert_receive {:created, ^task_actor, "sandbox-api"}, 2_000
    assert Tasks.status(task).environment == "api"

    assert {:ok, %{environments: [%{name: "api"}, %{name: "default"}]}} =
             Bree.Tools.Tasks.ListEnvironments.call(tool_ctx, %{})

    stop_servers()
  end

  test "an agent waits for its organization's runtime, then runs its queued turn", ctx do
    Repo.update_all(Bree.Runtimes.Runtime, set: [status: "provisioning", template: nil])
    {:ok, conv} = Conversations.create(ctx.scope)
    {:ok, %{turn: turn}} = Conversations.say(ctx.scope, conv, "hello")
    Process.sleep(100)
    assert Repo.reload(turn).status == "queued"
    assert Repo.reload(conv.front_agent).status == "pending"

    Bree.Runtimes.mark_ready(ctx.org.id, ctx.org.id, "sandbox-new", "new")
    assert_turn(turn, "completed")
    stop_servers()
  end

  @tag :capture_log
  test "an organization without model access fails its turns, saying how to fix it", ctx do
    {:ok, _} = Bree.Secrets.delete(ctx.scope, "anthropic")
    {:ok, conv} = Conversations.create(ctx.scope)
    {:ok, %{turn: turn}} = Conversations.say(ctx.scope, conv, "hello")
    assert assert_turn(turn, "failed").error =~ "bree models set anthropic"
    stop_servers()
  end

  # Servers outlive the test process, and with it Mox's stubs.
  defp stop_servers do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Bree.Agents.ServerSupervisor),
        do: DynamicSupervisor.terminate_child(Bree.Agents.ServerSupervisor, pid)
  end

  defp assert_turn(turn, status) do
    wait_until(fn -> Repo.reload(turn).status == status end)
    Repo.reload(turn)
  end

  defp wait_for_message(agent, source, n) do
    wait_until(fn -> length(messages(agent, source)) >= n end)
    messages(agent, source) |> Enum.at(n - 1)
  end

  defp messages(agent, source),
    do:
      Repo.all(
        from m in Message,
          where: m.agent_id == ^agent.id and m.source == ^source,
          order_by: m.inserted_at
      )

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end
end
