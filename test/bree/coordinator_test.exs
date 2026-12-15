defmodule Bree.CoordinatorTest do
  use Bree.DataCase, async: false
  use Oban.Testing, repo: Bree.Repo.Postgres

  import Mox
  alias Bree.{Agents, Conversations, Repo, Scope, Tasks}
  alias Bree.Agents.{Agent, Run}
  alias Bree.Conversations.Message
  alias Bree.Tools.Tasks.{StartTask, TaskEvents, TaskStatus}

  setup :set_mox_global

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
    start_supervised!(Bree.FakeRunner)
    start_supervised!(Bree.TestJobs)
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

    stub(Bree.SubstrateMock, :delete_actor, fn _, name ->
      send(test, {:deleted, name})
      {:ok, %{}}
    end)

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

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
      environments: environments,
      digests: Map.new(environments, &{&1, "d-" <> &1})
    }
  end

  test "a conversation's front agent answers, delegates, and hears back from its task", ctx do
    {:ok, conv} = Conversations.create(ctx.scope, %{title: "Release"})
    front = conv.front_agent
    assert_receive {:egress, name, rules}, 1_000
    assert name == front.sandbox_name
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

    {:ok, m1} = Conversations.say(ctx.scope, conv, "hello")
    run = assert_run(m1, "completed")
    assert Agents.run_text(run.id) == "echo: From Ada:\n\nhello"

    assert %{
             system_prompt: "You are Bree" <> _,
             mcp_servers: [%{name: "bree"}],
             mcp_tool_timeout_s: 4200,
             model_credential: "anthropic_oauth_token"
           } =
             Bree.FakeRunner.sessions()[front.sandbox_name]

    tool_ctx = %Bree.Tools.Context{agent: Repo.reload(front), org: ctx.org, principal: ctx.ada}

    assert {:error, "no one has sent you work" <> _} =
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

    assert n == task_agent.sandbox_name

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
        from(r in Run, where: r.agent_id == ^front.id and r.status == "completed"),
        :count
      ) == 3
    end)

    assert_receive {:suspended, ^n}, 2_000
    assert Tasks.status(Repo.reload(task)).runs == 2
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

    {:ok, held} = Tasks.message(Repo.reload(task), ctx.bob, "hold on", "human")
    wait_until(fn -> Repo.reload(held).status == "inserted" end)
    {:ok, _} = Tasks.stop(Repo.reload(task), ctx.ada)
    relay3 = wait_for_message(front, "core", 3)
    assert relay3.body =~ "was stopped by Ada before it finished"

    stop_servers()
  end

  test "an agent's server answers while its sandbox is being set up", ctx do
    test = self()

    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ ->
      send(test, {:creating, self()})

      receive do
        :go -> {:ok, %{name: name}}
      end
    end)

    {:ok, conv} = Conversations.create(ctx.scope)
    {:ok, m} = Conversations.say(ctx.scope, conv, "hello")
    assert_receive {:creating, step}, 2_000
    server = Bree.Agents.Server.whereis(conv.front_agent.id)
    assert %{step: %{name: :provision, pid: ^step}} = :sys.get_state(server)

    send(step, :go)
    assert_run(m, "completed")
    stop_servers()
  end

  @tag :capture_log
  test "a sandbox that can't be set up fails its messages loudly", ctx do
    stub(Bree.SubstrateMock, :create_actor, fn _, _, _ ->
      {:error, %Bree.Substrate.Error{status: 14, code: :unavailable, message: "no route"}}
    end)

    {:ok, conv} = Conversations.create(ctx.scope)
    {:ok, message} = Conversations.say(ctx.scope, conv, "hello")
    message = assert_message(message, "failed")
    assert message.error =~ "could not be set up: no route"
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
    {:ok, message} = Conversations.say(ctx.scope, conv, "hello")
    assert_run(message, "completed")
    stop_servers()
  end

  @tag :capture_log
  test "a message waits while its agent can't wake", ctx do
    previous = Application.get_env(:bree, Bree.Agents.Server)

    Application.put_env(
      :bree,
      Bree.Agents.Server,
      Keyword.put(previous, :provision_wait_ms, 10_000)
    )

    on_exit(fn -> Application.put_env(:bree, Bree.Agents.Server, previous) end)

    {:ok, conv} = Conversations.create(ctx.scope)
    {:ok, m1} = Conversations.say(ctx.scope, conv, "hello")
    assert_run(m1, "completed")

    Bree.FakeRunner.unreachable(2)
    {:ok, m2} = Conversations.say(ctx.scope, conv, "again")
    wait_until(fn -> Repo.reload(m2).status == "inserted" end, 600)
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
    {:ok, m} = Conversations.say(ctx.scope, conv, "hi")
    assert_run(m, "completed")

    tool_ctx = %Bree.Tools.Context{agent: front, org: ctx.org, principal: ctx.ada}

    {:ok, %{task_id: id}} =
      StartTask.call(tool_ctx, %{
        "title" => "Doomed",
        "instructions" => "x",
        "repository" => "acme/api"
      })

    relay = wait_for_message(front, "core", 1)
    assert relay.body =~ ~s(task "Doomed")
    assert relay.body =~ "could not be set up: no workers"
    {:ok, task} = Tasks.get(ctx.org.id, id)
    assert task.status == "failed"
    stop_servers()
  end

  @tag :capture_log
  test "a task whose checkout fails has its sandbox deleted at once, and a retry starts afresh",
       ctx do
    previous = Application.get_env(:bree, Bree.Agents.Server)
    on_exit(fn -> Application.put_env(:bree, Bree.Agents.Server, previous) end)
    test = self()

    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ ->
      send(test, {:created, name})
      {:ok, %{name: name}}
    end)

    {:ok, conv} = Conversations.create(ctx.scope)
    front = Repo.reload(conv.front_agent)
    {:ok, m} = Conversations.say(ctx.scope, conv, "hi")
    assert_run(m, "completed")

    Bree.FakeRunner.fail_exec("fatal: couldn't find remote ref")
    tool_ctx = %Bree.Tools.Context{agent: front, org: ctx.org, principal: ctx.ada}

    {:ok, %{task_id: id}} =
      StartTask.call(tool_ctx, %{
        "title" => "Doomed",
        "instructions" => "x",
        "repository" => "acme/api"
      })

    agent = Tasks.agent!(elem(Tasks.get(ctx.org.id, id), 1))
    sandbox = agent.sandbox_name
    assert_receive {:created, ^sandbox}, 2_000
    assert_receive {:deleted, ^sandbox}, 2_000
    wait_until(fn -> Repo.reload(agent).status == "failed" end)
    assert Repo.reload(agent).last_error =~ "checking out acme/api failed"

    assert [%{data: %{"sandbox" => ^sandbox, "reason" => "setting it up failed: " <> _}}] =
             Repo.all(
               from e in Bree.Audit.Event,
                 where: e.action == "agent.sandbox_deleted" and e.agent_id == ^agent.id
             )

    refute_received {:suspended, ^sandbox}

    Application.put_env(
      :bree,
      Bree.Agents.Server,
      Keyword.put(previous, :provision_retry_after_ms, 1)
    )

    {:ok, _} = Agents.send_message(Repo.reload(agent), ctx.ada, "try again", "core")
    Agents.Server.kick(agent)
    assert_receive {:created, ^sandbox}, 2_000
    wait_until(fn -> Repo.reload(agent).status == "ready" end)
    assert length(Bree.FakeRunner.execs({"acme", sandbox})) == 2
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
        tree: String.duplicate("b", 64),
        ref: "refs/heads/main",
        commit: String.duplicate("c", 40),
        digest: "d-api",
        status: "ready",
        template: "env-api",
        warm_tag: "warm-api"
      })

    {:ok, conv} = Conversations.create(ctx.scope)
    front = Repo.reload(conv.front_agent)
    {:ok, m} = Conversations.say(ctx.scope, conv, "hi")
    assert_run(m, "completed")
    front_sandbox = front.sandbox_name
    assert_received {:created, ^front_sandbox, "sandbox-test"}

    tool_ctx = %Bree.Tools.Context{agent: front, org: ctx.org, principal: ctx.ada}
    task = %{"title" => "API work", "instructions" => "y", "repository" => "acme/api"}

    assert {:error, "the repository defines several environments (api, web); name one"} =
             StartTask.call(tool_ctx, task)

    assert {:error, "the repository defines no environment db; it defines: api, web"} =
             StartTask.call(tool_ctx, Map.put(task, "environment", "db"))

    {:ok, %{task_id: id}} = StartTask.call(tool_ctx, Map.put(task, "environment", "api"))
    {:ok, task} = Tasks.get(ctx.org.id, id)
    assert task.build_id == ready.id
    task_sandbox = Tasks.agent!(task).sandbox_name
    assert_receive {:forked, ^task_sandbox, "env-api", "warm-api"}, 2_000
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

    assert Bree.FakeRunner.sessions()[Tasks.agent!(task).sandbox_name].system_prompt =~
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

  test "a conversation's open tasks in a repository are offered to continue, from any base, until the agent asks for a new one",
       ctx do
    {:ok, conv} = Conversations.create(ctx.scope)
    front = Repo.reload(conv.front_agent)
    tool_ctx = %Bree.Tools.Context{agent: front, org: ctx.org, principal: ctx.ada}
    ask = fn title -> %{"title" => title, "instructions" => title, "repository" => "acme/api"} end

    {:ok, %{task_id: id}} = StartTask.call(tool_ctx, ask.("Summarize the repository"))
    {:ok, task} = Tasks.get(ctx.org.id, id)
    assert task.branch == nil
    wait_for_message(front, "core", 1)

    assert {:ok, %{started: false, reason: reason, existing: [offered]}} =
             StartTask.call(tool_ctx, ask.("Edit the README"))

    assert reason =~ "message_task"
    assert %{task_id: ^id, in_this_conversation: true, branch: nil} = offered

    assert {:ok, %{started: false, existing: [%{task_id: ^id}]}} =
             StartTask.call(tool_ctx, Map.put(ask.("Edit the README"), "base", "feature/x"))

    assert [%{id: ^id}] = Tasks.continuable(ctx.org.id, ctx.ada, conv.id, ctx.repo, nil)
    assert Tasks.continuable(ctx.org.id, ctx.ada, nil, ctx.repo, nil) == []

    {:ok, other} = Conversations.create(ctx.scope)
    other_ctx = %{tool_ctx | agent: Repo.reload(other.front_agent)}
    assert {:ok, %{task_id: elsewhere}} = StartTask.call(other_ctx, ask.("Unrelated"))
    assert elsewhere != id

    assert {:ok, %{task_id: separate}} =
             StartTask.call(tool_ctx, Map.put(ask.("Separate work"), "new", true))

    assert separate not in [id, elsewhere]

    assert {:ok, %{started: false, existing: offered}} =
             StartTask.call(tool_ctx, ask.("More"))

    assert Enum.sort(Enum.map(offered, & &1.task_id)) == Enum.sort([id, separate])

    for t <- [id, separate],
        do: {:ok, _} = Tasks.cancel(elem(Tasks.get(ctx.org.id, t), 1), ctx.ada)

    assert {:ok, %{task_id: _}} = StartTask.call(tool_ctx, ask.("After cancelling"))

    direct = %{title: "Direct", intent: "x", repository: "acme/api"}
    {:ok, first} = Tasks.start(ctx.ada, direct)

    assert {:ok, second} = Tasks.start(ctx.ada, direct),
           "without a conversation, only a branch's tasks are offered"

    assert first.id != second.id

    stop_servers()
  end

  test "an agent waits for its organization's runtime, then sends its queued message", ctx do
    Repo.update_all(Bree.Runtimes.Runtime, set: [status: "provisioning", template: nil])
    {:ok, conv} = Conversations.create(ctx.scope)
    {:ok, message} = Conversations.say(ctx.scope, conv, "hello")
    Process.sleep(100)
    assert Repo.reload(message).status == "queued"
    assert Repo.reload(conv.front_agent).status == "pending"

    Bree.Runtimes.mark_ready(ctx.org.id, ctx.org.id, "sandbox-new", "new")
    assert_run(message, "completed")
    stop_servers()
  end

  @tag :capture_log
  test "an organization without model access fails its messages, saying how to fix it", ctx do
    {:ok, _} = Bree.Secrets.delete(ctx.scope, "anthropic")
    {:ok, conv} = Conversations.create(ctx.scope)
    {:ok, message} = Conversations.say(ctx.scope, conv, "hello")
    assert assert_message(message, "failed").error =~ "bree secrets set anthropic"
    stop_servers()
  end

  test "a task started directly is steered mid-run, acts for whoever steered it, and stops",
       ctx do
    attrs = %{title: "Spike", intent: "hold until told", repository: "acme/api"}
    {:ok, task} = Tasks.start(ctx.ada, attrs)
    assert task.conversation_id == nil
    agent = Tasks.agent!(task)
    target = {ctx.org.atespace, agent.sandbox_name}

    [first] = Repo.all(from m in Message, where: m.agent_id == ^agent.id)
    assert %{source: "human", conversation_id: nil} = first
    wait_until(fn -> Repo.reload(first).status == "inserted" end)
    assert Agents.acting_principal(agent.id).id == ctx.ada.id
    assert %{name: "Ada"} = Bree.FakeRunner.git(target)

    {:ok, steer} = Tasks.message(Repo.reload(task), ctx.bob, "go left", "human")
    run = assert_run(steer, "completed")
    assert Repo.reload(first).run_id == run.id, "one run took both messages"
    assert Agents.run_text(run.id) == "steered: From Bob:\n\ngo left"
    assert Bree.FakeRunner.git(target) == nil, "Bob has no linked account: nobody to commit as"
    wait_until(fn -> Repo.reload(task).status == "idle" end)
    assert Repo.reload(task).result =~ "steered: From Bob"

    run_id = run.id

    assert %{
             pending_messages: 0,
             last_seq: last_seq,
             recent_runs: [%{id: ^run_id, status: "completed"}],
             messages: [
               %{
                 from: "Bob",
                 via: "direct",
                 status: "inserted",
                 run_id: ^run_id,
                 body: "go left"
               },
               %{from: "Ada", status: "inserted", run_id: ^run_id, body: "hold until told"}
             ]
           } = Tasks.status(Repo.reload(task))

    assert last_seq > 0

    {:ok, held} = Tasks.message(Repo.reload(task), ctx.ada, "hold on", "human")
    wait_until(fn -> Repo.reload(held).status == "inserted" end)
    {:ok, _} = Tasks.stop(Repo.reload(task), ctx.ada)
    assert assert_run(held, "cancelled").stop_reason == "cancelled"
    assert Repo.reload(task).status == "idle", "stopping keeps the task open"

    on_pr = %{attrs | intent: "review"} |> Map.put(:pull_request, 7)
    {:ok, _} = Tasks.start(ctx.ada, on_pr)
    assert {:error, {:existing, [%{pull_request: 7}]}} = Tasks.start(ctx.ada, on_pr)

    assert Enum.map(Tasks.visible(ctx.org.id, ctx.ada, nil), & &1.title) |> Enum.member?("Spike")
    assert Tasks.visible(ctx.org.id, ctx.bob, nil) == []
    stop_servers()
  end

  test "a run's text keeps its messages apart", ctx do
    {:ok, conv} = Conversations.create(ctx.scope)
    {:ok, message} = Conversations.say(ctx.scope, conv, "answer in two parts")
    run = assert_run(message, "completed")
    assert Agents.run_text(run.id) == "Part one.\n\nPart two."
    stop_servers()
  end

  test "the core answers the harness's permission requests from policy", ctx do
    {:ok, conv} = Conversations.create(ctx.scope)
    {:ok, message} = Conversations.say(ctx.scope, conv, "permission please")
    run = assert_run(message, "completed")
    assert Agents.run_text(run.id) == "permission: yes"
    stop_servers()
  end

  describe "handling the runner's log" do
    @tag :capture_log
    test "a run's end that fails halfway is handled again, in full", ctx do
      {front, tool_ctx} = front(ctx)

      # The first time a task goes idle, which is part of handling its run's end, fails.
      for sql <- [
            "CREATE SEQUENCE failing_idles",
            """
            CREATE FUNCTION fail_first_idle() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
              IF nextval('failing_idles') = 1 THEN RAISE EXCEPTION 'not idle yet'; END IF;
              RETURN NEW;
            END $$
            """,
            """
            CREATE TRIGGER fail_first_idle BEFORE UPDATE ON tasks
              FOR EACH ROW WHEN (NEW.status = 'idle') EXECUTE FUNCTION fail_first_idle()
            """
          ],
          do: Bree.Repo.Postgres.query!(sql)

      {:ok, %{task_id: id}} =
        StartTask.call(tool_ctx, %{
          "title" => "Bump deps",
          "instructions" => "Update mix deps",
          "repository" => "acme/api"
        })

      relay = wait_for_message(front, "core", 1)
      assert relay.body =~ ~s(Task "Bump deps")
      {:ok, task} = Tasks.get(ctx.org.id, id)
      assert task.status == "idle"
      agent = Tasks.agent!(task)
      assert [%Run{status: "completed"}] = Repo.all(from r in Run, where: r.agent_id == ^agent.id)
      wait_until(fn -> length(messages(front, "core")) == 1 and not Agents.busy?(front.id) end)
      assert length(messages(front, "core")) == 1
      stop_servers()
    end

    test "an entry handled before changes nothing", ctx do
      {front, _} = front(ctx)
      {:ok, conv} = Conversations.get(ctx.scope, front.conversation_id)
      {:ok, held} = Conversations.say(ctx.scope, conv, "hold on")
      wait_until(fn -> Repo.reload(held).status == "inserted" end)

      ended =
        Repo.one!(
          from e in Agents.Event,
            where:
              e.agent_id == ^front.id and
                fragment("?->'message'->'params'->'update'->>'state' = 'idle'", e.payload),
            select: e.payload
        )

      server = Bree.Agents.Server.whereis(front.id)
      send(server, {:runner_event, ended})
      _ = :sys.get_state(server)
      assert %Run{status: "running"} = Repo.get!(Run, Repo.reload(held).run_id)

      assert Repo.aggregate(from(e in Agents.Event, where: e.agent_id == ^front.id), :count) ==
               Repo.reload(front).event_cursor

      stop_servers()
    end

    test "an agent has one running run at most", ctx do
      {front, _} = front(ctx)
      Agents.start_run!(front)
      assert_raise Ecto.ConstraintError, fn -> Agents.start_run!(front) end
      stop_servers()
    end

    test "a run's end owes its relay, which is tried apart from it", ctx do
      {front, tool_ctx} = front(ctx)
      stop_supervised!(Bree.TestJobs)

      {:ok, %{task_id: id}} =
        StartTask.call(tool_ctx, %{
          "title" => "Bump deps",
          "instructions" => "Update mix deps",
          "repository" => "acme/api"
        })

      wait_until(fn -> match?({:ok, %{status: "idle"}}, Tasks.get(ctx.org.id, id)) end)
      {:ok, task} = Tasks.get(ctx.org.id, id)
      run = Repo.one!(from r in Run, where: r.agent_id == ^task.agent_id)
      assert run.status == "completed"
      assert messages(front, "core") == []

      args = %{org_id: ctx.org.id, task_id: task.id, run_id: run.id}
      assert [job] = all_enqueued(worker: Bree.Jobs.Relay, args: args)
      assert :ok = perform_job(Bree.Jobs.Relay, job.args)
      assert [%Message{body: "Task \"Bump deps\"" <> _}] = messages(front, "core")
      wait_until(fn -> not Agents.busy?(front.id) end)
      stop_servers()
    end

    test "a run's outcome is relayed once", ctx do
      {front, tool_ctx} = front(ctx)

      {:ok, %{task_id: id}} =
        StartTask.call(tool_ctx, %{
          "title" => "Bump deps",
          "instructions" => "Update mix deps",
          "repository" => "acme/api"
        })

      wait_for_message(front, "core", 1)
      {:ok, task} = Tasks.get(ctx.org.id, id)
      agent = Tasks.agent!(task)
      run = Repo.one!(from r in Run, where: r.agent_id == ^agent.id)
      Tasks.run_ended(agent, run)
      assert length(messages(front, "core")) == 1
      stop_servers()
    end
  end

  test "what's broadcast about an agent is ids, for whoever follows it to read", ctx do
    {:ok, conv} = Conversations.create(ctx.scope)
    Agents.subscribe(conv.front_agent)
    {:ok, m} = Conversations.say(ctx.scope, conv, "hello")
    run = assert_run(m, "completed")

    told =
      Stream.repeatedly(fn ->
        receive do
          message -> message
        after
          0 -> nil
        end
      end)
      |> Enum.take_while(& &1)

    assert {:message, m.id} in told
    assert {:run, run.id} in told
    assert {:event, Agents.cursor(conv.front_agent.id), run.id} in told

    for message <- told,
        elem(message, 0) in [:message, :run, :event],
        part <- Tuple.to_list(message),
        do: assert(is_atom(part) or is_binary(part) or is_integer(part))

    stop_servers()
  end

  describe "a sandbox being evicted" do
    setup do
      test = self()

      stub(Bree.SubstrateMock, :suspend_actor, fn _, name, mode ->
        send(test, {:suspended, name, mode})
        {:ok, %{}}
      end)

      configure(idle_ms: 5_000, front_idle_ms: 5_000, eviction_wait_ms: 60_000)
    end

    defp configure(settings) do
      previous = Application.get_env(:bree, Bree.Agents.Server)
      Application.put_env(:bree, Bree.Agents.Server, Keyword.merge(previous, settings))
      on_exit(fn -> Application.put_env(:bree, Bree.Agents.Server, previous) end)
    end

    defp at_work(ctx) do
      {front, _} = front(ctx)
      {:ok, conv} = Conversations.get(ctx.scope, front.conversation_id)
      {:ok, held} = Conversations.say(ctx.scope, conv, "hold on")
      wait_until(fn -> Repo.reload(held).status == "inserted" end)
      {front, conv, held}
    end

    defp evictions(front),
      do:
        Repo.all(
          from e in Bree.Audit.Event,
            where: e.action == "agent.evicted" and e.agent_id == ^front.id
        )

    test "is suspended at once, and stored, when its agent has nothing in flight", ctx do
      {front, _} = front(ctx)
      name = front.sandbox_name
      refute_received {:suspended, _, _}

      Bree.FakeRunner.signal({ctx.org.atespace, name})
      assert_receive {:suspended, ^name, :sync}, 2_000
      wait_until(fn -> Bree.Agents.Server.whereis(front.id) == nil end)
      assert Repo.reload(front).evicted_at == nil
      assert [%{data: %{"at_work" => false}}] = evictions(front)
    end

    @tag :capture_log
    test "with its agent at work, is suspended when the agent starts a tool call, and woken to go on",
         ctx do
      {front, conv, held} = at_work(ctx)
      name = front.sandbox_name

      Bree.FakeRunner.signal({ctx.org.atespace, name})
      refute_receive {:suspended, _, _}, 300
      assert %DateTime{} = Repo.reload(front).evicted_at

      Bree.FakeRunner.tool_call({ctx.org.atespace, name})
      assert_receive {:suspended, ^name, :sync}, 2_000
      wait_until(fn -> Repo.reload(front).evicted_at == nil end)
      assert [%{data: %{"at_work" => true}}] = evictions(front)

      # Its server goes on following, which wakes it, and the run ends as it would have.
      assert is_pid(Bree.Agents.Server.whereis(front.id))
      {:ok, m} = Conversations.say(ctx.scope, conv, "finish up")
      assert assert_run(m, "completed").id == Repo.reload(held).run_id
      refute_receive {:suspended, _, _}, 100
      stop_servers()
    end

    @tag :capture_log
    test "with its agent at work, is suspended after the limit, whatever the agent is doing",
         ctx do
      configure(eviction_wait_ms: 400)
      {front, conv, held} = at_work(ctx)
      name = front.sandbox_name

      Bree.FakeRunner.signal({ctx.org.atespace, name})
      refute_receive {:suspended, _, _}, 200
      assert_receive {:suspended, ^name, :sync}, 2_000
      wait_until(fn -> Repo.reload(front).evicted_at == nil end)

      {:ok, m} = Conversations.say(ctx.scope, conv, "finish up")
      assert assert_run(m, "completed").id == Repo.reload(held).run_id
      stop_servers()
    end

    @tag :capture_log
    test "is suspended as soon as its agent's run ends", ctx do
      {front, conv, _held} = at_work(ctx)
      name = front.sandbox_name

      Bree.FakeRunner.signal({ctx.org.atespace, name})
      refute_receive {:suspended, _, _}, 300

      {:ok, m} = Conversations.say(ctx.scope, conv, "finish up")
      assert_run(m, "completed")
      assert_receive {:suspended, ^name, :sync}, 2_000
      wait_until(fn -> Bree.Agents.Server.whereis(front.id) == nil end)
    end

    @tag :capture_log
    test "that crashed all the same is returned to its last snapshot, and the people involved are told",
         ctx do
      configure(crash_check_ms: 50)
      {front, _} = front(ctx)
      target = {ctx.org.atespace, front.sandbox_name}
      {:ok, conv} = Conversations.get(ctx.scope, front.conversation_id)
      {:ok, before} = Conversations.say(ctx.scope, conv, "hello")
      assert_run(before, "completed")
      snapshot = length(Bree.FakeRunner.log(target))

      {:ok, held} = Conversations.say(ctx.scope, conv, "hold on")
      wait_until(fn -> Repo.reload(held).status == "inserted" end)
      wait_until(fn -> Agents.cursor(front.id) == length(Bree.FakeRunner.log(target)) end)
      read = Agents.cursor(front.id)

      stub(Bree.SubstrateMock, :get_actor, fn _, name ->
        state = if Bree.FakeRunner.lost?(target), do: :crashed, else: :running

        {:ok,
         %Bree.Substrate.Actor{name: name, state: state, crash_message: "its worker is gone"}}
      end)

      stub(Bree.SubstrateMock, :revert_actor, fn _, name ->
        Bree.FakeRunner.revert(target, snapshot)
        {:ok, %Bree.Substrate.Actor{name: name, state: :suspended}}
      end)

      Bree.FakeRunner.lose(target)

      # The run that was lost fails, saying why, to whoever follows it.
      wait_until(fn ->
        match?(%Run{status: "failed"}, Repo.get(Run, Repo.reload(held).run_id))
      end)

      assert Repo.get(Run, Repo.reload(held).run_id).error =~ "sandbox was lost"

      # The run fails before the revert is audited.
      wait_until(fn ->
        Repo.exists?(from e in Bree.Audit.Event, where: e.action == "agent.reverted")
      end)

      assert [%{data: %{"crash" => "its worker is gone"}}] =
               Repo.all(from e in Bree.Audit.Event, where: e.action == "agent.reverted")

      # The agent is told, in the sandbox as it was, and what it writes there is read.
      told = wait_for_message(front, "core", 1)
      assert told.body =~ "Your sandbox was lost"
      assert_run(told, "completed")
      assert Agents.cursor(front.id) > read
      assert List.last(Bree.FakeRunner.prompts(target)) =~ "Your sandbox was lost"
      stop_servers()
    end
  end

  describe "ownership (ADR 0028)" do
    # Another core node's incarnation, whose last heartbeat was `age_s` ago.
    defp instance(age_s) do
      id = Ecto.UUID.generate()

      Bree.Repo.Postgres.query!(
        """
        INSERT INTO core_instances (id, node, version, started_at, heartbeat_at)
        VALUES ($1, 'other@host', '0', now(), now() - make_interval(secs => $2))
        """,
        [Ecto.UUID.dump!(id), age_s]
      )

      id
    end

    # Makes `instance_id` the agent's owner, at a new epoch, as its acquiring the claim would.
    defp give(agent, instance_id) do
      %{rows: [[epoch]]} =
        Repo.query!(
          """
          INSERT INTO coordinator_claims AS c (kind, key, org_id, instance_id, epoch, inserted_at, updated_at)
          VALUES ('agent', $1, $2, $3, nextval('coordinator_epochs'), now(), now())
          ON CONFLICT (kind, key) DO UPDATE SET instance_id = EXCLUDED.instance_id, epoch = EXCLUDED.epoch
          RETURNING epoch
          """,
          [agent.id, Ecto.UUID.dump!(agent.org_id), Ecto.UUID.dump!(instance_id)]
        )

      epoch
    end

    defp idle(front) do
      wait_until(fn -> Bree.Agents.Server.whereis(front.id) == nil end)
    end

    test "an agent's owner sends its epoch, and gives the agent up when it stops", ctx do
      {front, _} = front(ctx)
      target = {ctx.org.atespace, front.sandbox_name}
      epoch = Bree.Claims.epoch("agent", front.id)
      assert Bree.FakeRunner.epoch(target) == epoch
      idle(front)
      assert Bree.Claims.owner_node("agent", front.id) == nil

      {:ok, conv} = Conversations.get(ctx.scope, front.conversation_id)
      {:ok, m} = Conversations.say(ctx.scope, conv, "again")
      assert_run(m, "completed")
      assert Bree.FakeRunner.epoch(target) > epoch
      stop_servers()
    end

    test "an agent another live instance owns isn't started here; its owner is told", ctx do
      {front, _} = front(ctx)
      idle(front)
      give(front, instance(1))
      Phoenix.PubSub.subscribe(Bree.PubSub, "agent-server:" <> front.id)

      {:ok, conv} = Conversations.get(ctx.scope, front.conversation_id)
      {:ok, m} = Conversations.say(ctx.scope, conv, "for the other node")
      assert_receive :kick
      Bree.Agents.Sweeper.sweep()
      assert Bree.Agents.Server.whereis(front.id) == nil
      assert Repo.reload(m).status == "queued"
    end

    test "an agent whose owner is no longer live is taken over, by the sweeper too", ctx do
      {front, _} = front(ctx)
      idle(front)
      stale = give(front, instance(60))

      {:ok, m} =
        %Message{
          org_id: front.org_id,
          conversation_id: front.conversation_id,
          agent_id: front.id,
          principal_id: ctx.ada.id,
          source: "human",
          status: "queued"
        }
        |> Message.changeset(%{body: "found by the sweeper"})
        |> Repo.insert()

      Bree.Agents.Sweeper.sweep()
      assert_run(m, "completed")
      assert Bree.FakeRunner.epoch({ctx.org.atespace, front.sandbox_name}) > stale
      stop_servers()
    end

    test "an agent's server finds work it was never told about", ctx do
      {front, _} = front(ctx)
      {:ok, conv} = Conversations.get(ctx.scope, front.conversation_id)
      {:ok, held} = Conversations.say(ctx.scope, conv, "hold on")
      wait_until(fn -> Repo.reload(held).status == "inserted" end)

      # Queued on another node, whose kick never arrived.
      {:ok, m} =
        %Message{
          org_id: front.org_id,
          conversation_id: front.conversation_id,
          agent_id: front.id,
          principal_id: ctx.ada.id,
          source: "human",
          status: "queued"
        }
        |> Message.changeset(%{body: "carry on"})
        |> Repo.insert()

      Bree.Agents.Sweeper.sweep()
      assert_run(m, "completed")
      stop_servers()
    end

    @tag :capture_log
    test "a server whose agent was taken over changes nothing more, and doesn't come back", ctx do
      {front, _} = front(ctx)
      {:ok, conv} = Conversations.get(ctx.scope, front.conversation_id)
      {:ok, held} = Conversations.say(ctx.scope, conv, "hold on")
      wait_until(fn -> Repo.reload(held).status == "inserted" end)
      target = {ctx.org.atespace, front.sandbox_name}
      wait_until(fn -> Agents.cursor(front.id) == length(Bree.FakeRunner.log(target)) end)
      server = Bree.Agents.Server.whereis(front.id)
      ref = Process.monitor(server)
      %{follower: follower} = :sys.get_state(server)
      cursor = Agents.cursor(front.id)

      # Another instance takes the agent, and its requests reach the runner.
      epoch = give(front, instance(1))
      Bree.FakeRunner.see_epoch(target, epoch)

      {:ok, late} = Conversations.say(ctx.scope, conv, "too late for the old owner")
      assert_receive {:DOWN, ^ref, :process, ^server, _}, 2_000
      Process.sleep(100)

      # Its stream of the runner's log is closed with it.
      refute Process.alive?(follower)
      assert Bree.Agents.Server.whereis(front.id) == nil
      assert Repo.reload(late).status == "queued"
      assert Agents.cursor(front.id) == cursor
      assert %Run{status: "running"} = Repo.get!(Run, Repo.reload(held).run_id)
      refute "too late for the old owner" in prompts_text(ctx, front)
    end

    @tag :capture_log
    test "a server whose agent was taken over doesn't suspend its sandbox", ctx do
      previous = Application.get_env(:bree, Bree.Agents.Server)
      Application.put_env(:bree, Bree.Agents.Server, Keyword.put(previous, :front_idle_ms, 400))
      on_exit(fn -> Application.put_env(:bree, Bree.Agents.Server, previous) end)

      {:ok, conv} = Conversations.create(ctx.scope)
      {:ok, m} = Conversations.say(ctx.scope, conv, "hello")
      assert_run(m, "completed")
      front = Repo.reload(conv.front_agent)
      server = Bree.Agents.Server.whereis(front.id)
      ref = Process.monitor(server)
      give(front, instance(1))

      assert_receive {:DOWN, ^ref, :process, ^server, {%Bree.Claims.Lost{}, _}}, 2_000
      refute_received {:suspended, _}
    end

    test "a server handed an agent waits until the claim is its own, then carries on", ctx do
      {front, _} = front(ctx)
      idle(front)
      owner = instance(1)

      held = %Bree.Claims.Claim{
        kind: "agent",
        key: front.id,
        org_id: ctx.org.id,
        instance_id: owner,
        epoch: give(front, owner)
      }

      key = {front.org_id, front.id}
      target = {ctx.org.atespace, front.sandbox_name}
      before = length(Bree.FakeRunner.log(target))

      assert :cold = Bree.Agents.Server.adopt(key, %{"v" => 99})
      assert :ok = Bree.Agents.Server.adopt(key, %{"v" => 1, "restarted" => false})
      standby = Bree.Agents.Server.whereis(front.id)

      # In standby it sends nothing, whatever it's told.
      {:ok, conv} = Conversations.get(ctx.scope, front.conversation_id)
      {:ok, m} = Conversations.say(ctx.scope, conv, "for the next owner")
      GenServer.cast(standby, :kick)
      _ = :sys.get_state(standby)
      assert Repo.reload(m).status == "queued"
      assert length(Bree.FakeRunner.log(target)) == before

      # The owner moves the claim here, which is what a handoff commits.
      {:ok, epoch} = Bree.Claims.transfer(held, Bree.Instance.id())
      assert :lost = Bree.Claims.transfer(held, Bree.Instance.id())
      assert :ok = Bree.Agents.Server.activate(key, epoch)
      assert_run(m, "completed")
      assert Bree.FakeRunner.epoch(target) == epoch
      stop_servers()
    end

    test "a server in standby finds out by itself whose the claim is", ctx do
      previous = Application.get_env(:bree, Bree.Agents.Server)
      Application.put_env(:bree, Bree.Agents.Server, Keyword.put(previous, :adopt_ms, 100))
      on_exit(fn -> Application.put_env(:bree, Bree.Agents.Server, previous) end)

      {front, _} = front(ctx)
      idle(front)
      key = {front.org_id, front.id}

      # Never handed the claim: it stops.
      give(front, instance(1))
      assert :ok = Bree.Agents.Server.adopt(key, %{"v" => 1})
      ref = Process.monitor(Bree.Agents.Server.whereis(front.id))
      assert_receive {:DOWN, ^ref, :process, _, :normal}, 2_000

      # Handed the claim, but never told: it carries on.
      assert :ok = Bree.Agents.Server.adopt(key, %{"v" => 1})
      give(front, Bree.Instance.id())
      {:ok, conv} = Conversations.get(ctx.scope, front.conversation_id)
      {:ok, m} = Conversations.say(ctx.scope, conv, "nobody told it")
      assert_run(m, "completed")
      stop_servers()
    end

    defp prompts_text(ctx, front) do
      {ctx.org.atespace, front.sandbox_name}
      |> Bree.FakeRunner.prompts()
      |> Enum.map(&String.replace(&1, ~r/^From \w+:\n\n/, ""))
    end
  end

  # A conversation whose front agent has answered once.
  defp front(ctx) do
    {:ok, conv} = Conversations.create(ctx.scope)
    {:ok, m} = Conversations.say(ctx.scope, conv, "hello")
    assert_run(m, "completed")
    front = Repo.reload(conv.front_agent)
    {front, %Bree.Tools.Context{agent: front, org: ctx.org, principal: ctx.ada}}
  end

  # Servers outlive the test process, and with it Mox's stubs.
  defp stop_servers do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Bree.Agents.ServerSupervisor),
        do: DynamicSupervisor.terminate_child(Bree.Agents.ServerSupervisor, pid)
  end

  defp assert_message(message, status) do
    wait_until(fn -> Repo.reload(message).status == status end)
    Repo.reload(message)
  end

  # The run the message joined, once it has ended with `status`.
  defp assert_run(message, status) do
    wait_until(fn ->
      case Repo.reload(message).run_id do
        nil -> false
        id -> Repo.get!(Run, id).status == status
      end
    end)

    Repo.get!(Run, Repo.reload(message).run_id)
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
