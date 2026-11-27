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
    {ada_user, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    {_bob_user, bob} = Bree.Fixtures.member!(org, "bob")
    repo = Bree.Fixtures.github!(org, ada)
    Bree.Fixtures.link_github!(ada_user, "ada")
    Bree.Fixtures.stub_github(["ada"], %{7 => "feature/x"})
    Repo.put_org(org.id)

    stub(Bree.BuilderMock, :fetch_git, fn _org, _url, ref, _cred ->
      {:ok, fetched(ref)}
    end)

    Repo.insert!(%Bree.Runtimes.Runtime{
      org_id: org.id,
      status: "ready",
      template: "sandbox-test",
      spec_digest: "test"
    })

    scope = Scope.new(org, ada)
    {:ok, _} = Bree.Secrets.put(scope, "anthropic", "anthropic_oauth_token", "sk-ant-oat-test")
    %{org: org, ada: ada, bob: bob, scope: scope, repo: repo}
  end

  defp fetched(ref, environments \\ []) do
    %{
      tree: String.duplicate("a", 64),
      commit: String.duplicate("c", 40),
      ref: "refs/heads/" <> (ref || "main"),
      environments: environments
    }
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
             StartTask.call(%{tool_ctx | principal: nil}, %{
               "title" => "x",
               "instructions" => "y",
               "repository" => "acme/api"
             })

    assert {:error, "the organization has no repository acme/web; it has: acme/api"} =
             StartTask.call(tool_ctx, %{
               "title" => "x",
               "instructions" => "y",
               "repository" => "acme/web"
             })

    assert {:error, "Bob hasn't linked a github account" <> _} =
             StartTask.call(%{tool_ctx | principal: ctx.bob}, %{
               "title" => "x",
               "instructions" => "y",
               "repository" => "acme/api"
             })

    {:ok, %{task_id: task_id}} =
      StartTask.call(tool_ctx, %{
        "title" => "Bump deps",
        "instructions" => "Update mix deps",
        "repository" => "acme/api"
      })

    {:ok, task} = Tasks.get(ctx.org.id, task_id)
    assert %{ref: "refs/heads/main", branch: nil, environment: nil, build_id: nil} = task

    task_agent = Tasks.agent!(task)
    # A task agent reaches the model, the tool gateway and the git gateway.
    assert_receive {:egress, n,
                    [
                      %{https: %{hostnames: ["api.anthropic.com"]}},
                      %{http: %{hostnames: ["core.test.svc"]}},
                      %{http: %{hostnames: ["gitgw.test.svc"]}}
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
    other_ctx = %{tool_ctx | agent: other.front_agent, principal: ctx.bob}
    assert {:error, "no task " <> _} = TaskStatus.call(other_ctx, %{"task_id" => task.id})
    assert {:ok, _} = TaskStatus.call(%{other_ctx | principal: ctx.ada}, %{"task_id" => task.id})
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
      StartTask.call(tool_ctx, %{
        "title" => "Doomed",
        "instructions" => "x",
        "repository" => "acme/api"
      })

    relay = wait_for_message(front, "core", 1)
    assert relay.body =~ ~s(Task "Doomed")
    assert relay.body =~ "could not be set up: no workers"
    {:ok, task} = Tasks.get(ctx.org.id, id)
    assert task.status == "failed"
    stop_servers()
  end

  test "a task's workspace starts from its build; the generic environment from the runtime's",
       ctx do
    test = self()

    stub(Bree.SubstrateMock, :create_actor, fn _, name, template ->
      send(test, {:created, name, template})
      {:ok, %{name: name}}
    end)

    stub(Bree.SubstrateMock, :fork_actor, fn _, name, template, tag ->
      send(test, {:forked, name, template, tag})
      {:ok, %{name: name}}
    end)

    stub(Bree.BuilderMock, :fetch_git, fn _org, _url, ref, _cred ->
      {:ok, fetched(ref, ["api", "web"])}
    end)

    ready =
      Repo.insert!(%Bree.Builds.Build{
        org_id: ctx.org.id,
        repository_id: ctx.repo.id,
        environment: "api",
        principal_id: ctx.ada.id,
        tree: String.duplicate("a", 64),
        ref: "refs/heads/main",
        commit: String.duplicate("c", 40),
        status: "ready",
        template: "env-api",
        warm_tag: "warm-api"
      })

    {:ok, conv} = Conversations.create(ctx.scope)
    front = Repo.reload(conv.front_agent)
    {:ok, %{turn: t}} = Conversations.say(ctx.scope, conv, "hi")
    assert_turn(t, "completed")
    front_actor = front.actor_name
    assert_received {:created, ^front_actor, "sandbox-test"}

    tool_ctx = %Bree.Tools.Context{agent: front, org: ctx.org, principal: ctx.ada}
    task = %{"title" => "API work", "instructions" => "y", "repository" => "acme/api"}

    assert {:error, "the repository defines several environments (api, web); name one"} =
             StartTask.call(tool_ctx, task)

    assert {:error, "the repository defines no environment db; it defines: api, web"} =
             StartTask.call(tool_ctx, Map.put(task, "environment", "db"))

    {:ok, %{task_id: id}} = StartTask.call(tool_ctx, Map.put(task, "environment", "api"))
    {:ok, task} = Tasks.get(ctx.org.id, id)
    assert task.build_id == ready.id
    task_actor = Tasks.agent!(task).actor_name
    assert_receive {:forked, ^task_actor, "env-api", "warm-api"}, 2_000
    assert Tasks.status(task).environment == "api"

    assert {:ok, %{repositories: [%{repository: "acme/api", default_branch: "main"}]}} =
             Bree.Tools.Git.ListRepositories.call(tool_ctx, %{})

    stop_servers()
  end

  test "work on a branch continues its task unless asked for a new one, from any conversation",
       ctx do
    {:ok, conv} = Conversations.create(ctx.scope)
    front = Repo.reload(conv.front_agent)
    tool_ctx = %Bree.Tools.Context{agent: front, org: ctx.org, principal: ctx.ada}

    {:ok, %{task_id: id}} =
      StartTask.call(tool_ctx, %{
        "title" => "Review fixes",
        "instructions" => "Address the review",
        "repository" => "acme/api",
        "pull_request" => 7
      })

    {:ok, task} = Tasks.get(ctx.org.id, id)

    assert %{
             branch: "feature/x",
             ref: "refs/heads/feature/x",
             pull_request: 7,
             pull_request_url: "https://github.com/acme/api/pull/7"
           } = task

    wait_for_message(front, "core", 1)

    assert Bree.FakeRunner.sessions()[Tasks.agent!(task).actor_name].system_prompt =~
             "on feature/x, the branch of pull request #7"

    {:ok, other} = Conversations.create(ctx.scope)
    other_front = Repo.reload(other.front_agent)
    other_ctx = %{tool_ctx | agent: other_front}
    again = %{"title" => "More", "instructions" => "More", "repository" => "acme/api"}

    assert {:ok, %{started: false, existing: [existing]}} =
             StartTask.call(other_ctx, Map.put(again, "base", "feature/x"))

    assert %{
             task_id: ^id,
             branch: "feature/x",
             pull_request: %{number: 7},
             requested_by: "Ada",
             in_this_conversation: false
           } = existing

    assert {:ok, %{tasks: [%{task_id: ^id}]}} =
             Bree.Tools.Tasks.ListTasks.call(other_ctx, %{
               "repository" => "acme/api",
               "pull_request" => 7
             })

    assert {:ok, %{tasks: []}} =
             Bree.Tools.Tasks.ListTasks.call(%{other_ctx | principal: ctx.bob}, %{})

    {:ok, _} =
      Bree.Tools.Tasks.MessageTask.call(other_ctx, %{"task_id" => id, "message" => "and docs"})

    relay = wait_for_message(other_front, "core", 1)
    assert relay.body =~ ~s(Task "Review fixes")
    assert relay.body =~ "and docs"

    assert {:ok, %{task_id: new_id}} =
             StartTask.call(
               other_ctx,
               again |> Map.put("base", "feature/x") |> Map.put("new", true)
             )

    assert new_id != id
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
