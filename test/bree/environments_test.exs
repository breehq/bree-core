defmodule Bree.EnvironmentsTest do
  use Bree.DataCase, async: false
  use Oban.Testing, repo: Bree.Repo.Postgres

  import Mox
  alias Bree.{Agents, Builds, FakeRunner, Repo, Scope, Tasks}
  alias Bree.Builds.Build
  alias Bree.Conversations.Message
  alias Bree.Tools.Context

  alias Bree.Tools.Environments.{
    BuildEnvironment,
    EnvironmentInfo,
    MoveToEnvironment,
    ValidateEnvironment
  }

  setup :set_mox_global

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
    start_supervised!(FakeRunner)
    start_supervised!(Bree.TestJobs)
    previous = Application.get_env(:bree, Bree.Runner)
    Application.put_env(:bree, Bree.Runner, impl: FakeRunner)
    on_exit(fn -> Application.put_env(:bree, Bree.Runner, previous) end)

    test = self()
    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)

    stub(Bree.SubstrateMock, :fork_actor, fn _, name, template, tag ->
      send(test, {:forked, name, template, tag})
      {:ok, %{name: name}}
    end)

    stub(Bree.SubstrateMock, :put_egress_policy, fn _, _, _ -> {:ok, %{}} end)

    stub(Bree.SubstrateMock, :suspend_actor, fn _, name, _ ->
      send(test, {:suspended, name}) && {:ok, %{}}
    end)

    stub(Bree.SubstrateMock, :delete_actor, fn _, name ->
      send(test, {:deleted, name}) && {:ok, %{}}
    end)

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {ada_user, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    repo = Bree.Fixtures.github!(org, ada)
    Bree.Fixtures.link_github!(ada_user, "ada")
    Bree.Fixtures.stub_github(["ada"])
    Repo.put_org(org.id)

    stub(Bree.BuilderMock, :fetch_git, fn _org, _url, ref, _cred ->
      {:ok,
       %{
         tree: String.duplicate("a", 64),
         commit: String.duplicate("c", 40),
         ref: "refs/heads/" <> (ref || "main"),
         environments: ["demo"],
         digests: %{"demo" => "d-demo"}
       }}
    end)

    stub(Bree.BuilderMock, :build, fn _, _, _ ->
      {:ok, %{"event" => "failed", "message" => "step tools failed"}}
    end)

    scope = Scope.new(org, ada)
    {:ok, _} = Bree.Secrets.put(scope, "anthropic", "anthropic_oauth_token", "sk-ant-oat-test")

    build = fn digest, template ->
      Repo.insert!(%Build{
        org_id: org.id,
        repository_id: repo.id,
        environment: "demo",
        principal_id: ada.id,
        tree: String.duplicate("b", 64),
        ref: "refs/heads/main",
        commit: String.duplicate("c", 40),
        digest: digest,
        status: "ready",
        template: template,
        warm_tag: "warm-" <> template,
        runtime: %{"services" => %{"db" => %{"image" => "postgres"}}}
      })
    end

    current = build.("d-demo", "env-demo")
    next = build.("d-next", "env-next")
    %{org: org, ada: ada, repo: repo, current: current, next: next}
  end

  defp start_task(ctx, intent \\ "hold until told") do
    {:ok, task} = Tasks.start(ctx.ada, %{title: "Env", intent: intent, repository: "acme/api"})
    agent = Tasks.agent!(task)
    [first] = Repo.all(from m in Message, where: m.agent_id == ^agent.id)
    wait_until(fn -> Repo.reload(first).status == "inserted" end)
    {task, Repo.reload(agent)}
  end

  defp tool(ctx, agent), do: %Context{agent: agent, org: ctx.org, principal: ctx.ada}
  defp target(ctx, sandbox), do: {ctx.org.atespace, sandbox}

  test "a ready build tells the agent to move into it, and what a cached step means" do
    ready = %Build{
      id: "b1",
      environment: "demo",
      status: "ready",
      steps: %{
        "tools" => %{"status" => "cached"},
        "app" => %{"status" => "done", "seconds" => 1.2}
      }
    }

    text = Bree.Workspaces.build_outcome(ready)
    assert text =~ "Steps: app done in 1s, tools cached."
    assert text =~ "A changed step never comes from the cache."
    assert text =~ "Move into it now with move_to_environment"
    refute Bree.Workspaces.build_outcome(%{ready | steps: %{}}) =~ "cached step"
  end

  test "a run that ends to wait for its build or move isn't reported", ctx do
    {task, agent} = start_task(ctx)
    run = %Bree.Agents.Run{id: UUIDv7.generate(), status: "completed"}

    Agents.update_agent!(agent, pending_move: %{"build_id" => ctx.next.id})
    Tasks.run_ended(agent, run)
    assert Repo.reload(task).status == "working"

    Agents.update_agent!(Repo.reload(agent), pending_move: nil)
    building = Repo.insert!(%{ctx.next | id: nil, status: "building", task_id: task.id})
    Tasks.run_ended(agent, run)
    assert Repo.reload(task).status == "working"

    building |> Ecto.Changeset.change(status: "ready") |> Repo.update!()
    Tasks.run_ended(agent, run)

    assert Repo.reload(task).status == "idle"
    stop_servers()
  end

  test "a task starts from the build of its digest", ctx do
    {task, agent} = start_task(ctx)
    assert task.build_id == ctx.current.id
    sandbox = agent.sandbox_name
    assert_receive {:forked, ^sandbox, "env-demo", "warm-env-demo"}, 1_000
    stop_servers()
  end

  test "the agent moves into a new sandbox when its run ends, with its session and chosen files",
       ctx do
    {task, agent} = start_task(ctx)
    old = agent.sandbox_name
    FakeRunner.put_workspace(target(ctx, old), %{"app.rb" => "x", "notes.md" => "n"})

    assert {:ok, text} =
             MoveToEnvironment.call(tool(ctx, agent), %{
               "build_id" => ctx.next.id,
               "carry" => ["notes.md"]
             })

    assert text =~ "when this turn ends"

    assert {:error, _} =
             MoveToEnvironment.call(tool(ctx, agent), %{
               "build_id" => ctx.next.id,
               "carry" => ["../x"]
             })

    {:ok, _} = Tasks.message(task, ctx.ada, "that's all", "human")
    # The agent's sandbox and the task's build are written one after the other.
    wait_until(fn ->
      Repo.reload(agent).sandbox_name != old and Repo.reload(task).build_id == ctx.next.id
    end)

    agent = Repo.reload(agent)
    new = agent.sandbox_name
    # The sandbox is named after the epoch of the server that made it.
    assert new == String.replace(new, ~r/-e\d+$/, "") <> "-e#{FakeRunner.epoch(target(ctx, new))}"
    assert_receive {:forked, ^new, "env-next", "warm-env-next"}, 1_000
    assert agent.previous_sandbox == old
    assert agent.pending_move == nil

    assert FakeRunner.imported(target(ctx, new))
    assert FakeRunner.files(target(ctx, new))
    assert [{^old, ^new, %{repository: "local", paths: ["notes.md"]}}] = FakeRunner.copies()
    assert agent.next_sandbox == nil
    assert FakeRunner.sessions()[new].acp_session_id == agent.acp_session_id
    assert_receive {:suspended, ^old}, 1_000

    wait_until(fn -> Enum.any?(FakeRunner.prompts(target(ctx, new)), &(&1 =~ "You've moved")) end)
    [moved] = FakeRunner.prompts(target(ctx, new))
    assert moved =~ "From Bree's core, for Ada:"
    assert moved =~ "and: notes.md"
    assert moved =~ "services (db)"

    # The first run in the new sandbox went well, so the old one goes.
    assert_receive {:deleted, ^old}, 2_000
    wait_until(fn -> Repo.reload(agent).previous_sandbox == nil end)

    seqs = for e <- Agents.list_events(agent.id, 0, 1_000), do: e.seq
    assert seqs == Enum.to_list(1..length(seqs))

    assert length(seqs) ==
             length(FakeRunner.log(target(ctx, old))) + length(FakeRunner.log(target(ctx, new)))

    stop_servers()
  end

  @tag :capture_log
  test "a move its server stopped in the middle of is made by the next", ctx do
    {task, agent} = start_task(ctx)
    old = agent.sandbox_name

    {:ok, _} =
      MoveToEnvironment.call(tool(ctx, agent), %{"build_id" => ctx.next.id, "carry" => []})

    FakeRunner.hold_copies()
    {:ok, _} = Tasks.message(task, ctx.ada, "that's all", "human")
    wait_until(fn -> FakeRunner.copying() != nil end)
    making = FakeRunner.copying()
    assert %{next_sandbox: ^making, sandbox_name: ^old, pending_move: %{}} = Repo.reload(agent)

    server = Bree.Agents.Server.whereis(agent.id)
    # The server answers while the move is under way.
    assert %{step: %{name: :move}} = :sys.get_state(server)
    ref = Process.monitor(server)
    Process.exit(server, :kill)
    assert_receive {:DOWN, ^ref, :process, ^server, :killed}

    FakeRunner.release_copies()
    wait_until(fn -> Repo.reload(agent).sandbox_name == making end)
    assert %{next_sandbox: nil, pending_move: nil, previous_sandbox: ^old} = Repo.reload(agent)

    wait_until(fn ->
      Enum.any?(FakeRunner.prompts(target(ctx, making)), &(&1 =~ "You've moved"))
    end)

    assert [_] = FakeRunner.prompts(target(ctx, making))
    stop_servers()
  end

  test "a move carries the whole repository when its own work can't be restored", ctx do
    {task, agent} = start_task(ctx)
    old = agent.sandbox_name
    {:ok, _} = MoveToEnvironment.call(tool(ctx, agent), %{"build_id" => ctx.next.id})
    FakeRunner.fail_restore()
    {:ok, _} = Tasks.message(task, ctx.ada, "that's all", "human")

    wait_until(fn -> Repo.reload(agent).sandbox_name != old end)
    new = Repo.reload(agent).sandbox_name

    assert [{^old, ^new, %{repository: "local"}}, {^old, ^new, %{repository: "whole"}}] =
             FakeRunner.copies()

    stop_servers()
  end

  test "the git gateway knows the sandbox an agent is moving into", ctx do
    {_task, agent} = start_task(ctx)
    Agents.update_agent!(Repo.reload(agent), next_sandbox: "t-next")
    assert {%{id: id}, _org} = Bree.Agents.Lookup.by_sandbox(ctx.org.atespace, "t-next")
    assert id == agent.id
    assert Bree.Agents.Lookup.by_sandbox(ctx.org.atespace, "t-other") == nil
    stop_servers()
  end

  test "a failed move leaves the agent where it was, and tells it", ctx do
    {task, agent} = start_task(ctx)
    old = agent.sandbox_name
    {:ok, _} = MoveToEnvironment.call(tool(ctx, agent), %{"build_id" => ctx.next.id})
    FakeRunner.fail_archives("disk full")
    {:ok, _} = Tasks.message(task, ctx.ada, "that's all", "human")

    wait_until(fn ->
      Enum.any?(FakeRunner.prompts(target(ctx, old)), &(&1 =~ "Moving to build"))
    end)

    prompt = FakeRunner.prompts(target(ctx, old)) |> List.last()
    assert prompt =~ "disk full"
    assert prompt =~ "You're still in the same sandbox"
    agent = Repo.reload(agent)
    assert agent.sandbox_name == old
    assert agent.pending_move == nil
    assert Repo.reload(task).build_id == ctx.current.id
    stop_servers()
  end

  test "when the first run in the new sandbox fails, the agent moves back", ctx do
    {task, agent} = start_task(ctx)
    old = agent.sandbox_name
    {:ok, _} = MoveToEnvironment.call(tool(ctx, agent), %{"build_id" => ctx.next.id})
    FakeRunner.fail_runs(1)
    {:ok, _} = Tasks.message(task, ctx.ada, "that's all", "human")

    wait_until(fn -> Enum.any?(FakeRunner.prompts(target(ctx, old)), &(&1 =~ "you're back")) end)
    agent = Repo.reload(agent)
    assert agent.sandbox_name == old
    assert agent.previous_sandbox == nil
    assert_receive {:deleted, new} when new != old, 1_000

    seqs = for e <- Agents.list_events(agent.id, 0, 1_000), do: e.seq
    assert seqs == Enum.uniq(seqs)
    stop_servers()
  end

  test "validate_environment checks the workspace's definitions", ctx do
    {_task, agent} = start_task(ctx)
    text = "version: 1\n"

    FakeRunner.put_workspace(target(ctx, agent.sandbox_name), %{
      ".bree/environments/demo.yml" => text,
      "app.rb" => "x"
    })

    expect(Bree.BuilderMock, :validate, fn %{"demo" => ^text} ->
      {:ok,
       %{
         "environments" => [
           %{"name" => "demo", "problems" => [%{"path" => "base", "message" => "required"}]}
         ]
       }}
    end)

    assert {:ok, %{valid: false, environments: [%{"name" => "demo"}]}} =
             ValidateEnvironment.call(tool(ctx, agent), %{})

    assert {:error, "the workspace has no .bree/environments/web.yml"} =
             ValidateEnvironment.call(tool(ctx, agent), %{"environment" => "web"})

    stop_servers()
  end

  test "a checkout runs once per task where the runner keeps keyed execs", ctx do
    {_task, plain} = start_task(ctx)
    assert [checkout] = FakeRunner.execs(target(ctx, plain.sandbox_name))
    refute Map.has_key?(checkout, :id)

    FakeRunner.features(["epoch", "exec_id"])
    {task, keyed} = start_task(ctx, "hold for the second task")
    id = "checkout-" <> task.id
    assert [%{id: ^id}] = FakeRunner.execs(target(ctx, keyed.sandbox_name))
    stop_servers()
  end

  test "a workspace build a restart interrupted still tells its agent how it ended", ctx do
    {task, agent} = start_task(ctx)

    build =
      Repo.with_org(ctx.org.id, fn ->
        Repo.insert!(%Build{
          org_id: ctx.org.id,
          repository_id: task.repository_id,
          environment: "demo",
          principal_id: ctx.ada.id,
          task_id: task.id,
          tree: String.duplicate("e", 64),
          digest: "d-demo",
          commit: String.duplicate("c", 40),
          status: "building"
        })
      end)

    :ok = Builds.sweep(0)
    wait_until(fn -> Builds.get(ctx.org.id, build.id).status == "failed" end)

    wait_until(fn ->
      Enum.any?(
        FakeRunner.prompts(target(ctx, agent.sandbox_name)),
        &(&1 =~ "you built from your workspace failed")
      )
    end)

    stop_servers()
  end

  test "a build's end owes its agent the outcome, once; not a build an owner approved", ctx do
    {task, agent} = start_task(ctx)
    stop_supervised!(Bree.TestJobs)

    [asked, approved] =
      for options <- [%{}, %{"secrets" => ["npm"]}] do
        Repo.insert!(%Build{
          org_id: ctx.org.id,
          repository_id: task.repository_id,
          environment: "demo",
          principal_id: ctx.ada.id,
          task_id: task.id,
          tree: String.duplicate("e", 64),
          digest: "d-demo",
          commit: String.duplicate("c", 40),
          options: options,
          status: "building"
        })
      end

    {:ok, _} = Builds.mark_failed(asked, "step tools failed")
    {:ok, _} = Builds.mark_failed(approved, "step tools failed")
    assert [job] = all_enqueued(worker: Bree.Jobs.BuildReport)
    assert job.args == %{"org_id" => ctx.org.id, "build_id" => asked.id}

    assert :ok = perform_job(Bree.Jobs.BuildReport, job.args)
    assert :ok = perform_job(Bree.Jobs.BuildReport, job.args)

    told =
      from m in Message, where: m.agent_id == ^agent.id and m.key == ^"build-ended:#{asked.id}"

    assert [%Message{source: "core", body: "The demo environment you built" <> _}] =
             Repo.all(told)

    stop_servers()
  end

  test "build_environment reuses a ready build of the same digest, or builds and tells the agent",
       ctx do
    {task, agent} = start_task(ctx)

    archive = fn digest ->
      fn _org, _bin ->
        {:ok,
         %{tree: String.duplicate("e", 64), environments: ["demo"], digests: %{"demo" => digest}}}
      end
    end

    stub(Bree.BuilderMock, :put_archive, archive.("d-next"))

    assert {:ok, %{build_id: id, status: "ready", note: note}} =
             BuildEnvironment.call(tool(ctx, agent), %{})

    assert note =~ "reuses"
    reused = Builds.get(ctx.org.id, id)
    assert reused.task_id == task.id and reused.template == "env-next" and reused.ref == nil

    stub(Bree.BuilderMock, :put_archive, archive.("d-other"))

    assert {:ok, %{build_id: id2, status: "building"}} =
             BuildEnvironment.call(tool(ctx, agent), %{})

    wait_until(fn -> Builds.get(ctx.org.id, id2).status == "failed" end)

    wait_until(fn ->
      Enum.any?(
        FakeRunner.prompts(target(ctx, agent.sandbox_name)),
        &(&1 =~ "you built from your workspace failed")
      )
    end)

    assert {:ok, info} = EnvironmentInfo.call(tool(ctx, agent), %{})
    assert info.build.id == ctx.current.id
    assert info.branch.same_as_workspace == true
    assert Enum.map(info.requested_builds, & &1.id) == [id2, id]
    assert hd(info.requested_builds).source == "workspace"
    stop_servers()
  end

  test "a push builds only the environments whose digest has no build", ctx do
    stub(Bree.BuilderMock, :fetch_git, fn _org, _url, _ref, _cred ->
      {:ok,
       %{
         tree: String.duplicate("f", 64),
         commit: String.duplicate("d", 40),
         ref: "refs/heads/feature",
         environments: ["demo", "web"],
         digests: %{"demo" => "d-demo", "web" => "d-web"}
       }}
    end)

    Repo.insert!(%Bree.Accounts.Principal{
      org_id: ctx.org.id,
      kind: "bree",
      handle: "bree",
      name: "Bree"
    })

    assert {:ok, [id]} = Builds.on_push(ctx.repo, "feature")
    build = Builds.get(ctx.org.id, id)
    assert build.environment == "web" and build.digest == "d-web"
    assert Repo.get!(Bree.Accounts.Principal, build.principal_id).kind == "bree"
    wait_until(fn -> Builds.get(ctx.org.id, id).status == "failed" end)

    # A definition that failed isn't built again by the next push, only when asked.
    assert {:ok, []} = Builds.on_push(ctx.repo, "feature")
    assert {:ok, [again]} = Builds.on_push(ctx.repo, "feature", retry_failed: true)
    assert Builds.get(ctx.org.id, again).environment == "web"
    wait_until(fn -> Builds.get(ctx.org.id, again).status == "failed" end)

    assert {:ok, %{repository: "42", branch: "x"}} =
             Bree.GitProviders.GitHub.pushed_branch("push", %{
               "ref" => "refs/heads/x",
               "deleted" => false,
               "repository" => %{"id" => 42}
             })

    assert :ignore =
             Bree.GitProviders.GitHub.pushed_branch("push", %{
               "ref" => "refs/tags/v1",
               "deleted" => false,
               "repository" => %{"id" => 42}
             })
  end

  test "the default branch keeps each snapshot current, one refresh at a time", ctx do
    Repo.insert!(%Bree.Accounts.Principal{
      org_id: ctx.org.id,
      kind: "bree",
      handle: "bree",
      name: "Bree"
    })

    {:ok, head} = Agent.start_link(fn -> {"1", "k1"} end)

    stub(Bree.BuilderMock, :fetch_git, fn _org, _url, ref, _cred ->
      {commit, contents} = Agent.get(head, & &1)

      {:ok,
       %{
         tree: String.duplicate(commit, 64),
         commit: String.duplicate(commit, 40),
         ref: "refs/heads/" <> (ref || "main"),
         environments: ["demo"],
         digests: %{"demo" => "d-demo"},
         contents: %{"demo" => contents}
       }}
    end)

    test = self()

    stub(Bree.BuilderMock, :build, fn _, _, _ ->
      send(test, {:building, self()})
      receive do: (:go -> :ok)
      {:ok, %{"event" => "failed", "message" => "stop here"}}
    end)

    # Same digest, contents no build holds: the snapshot is refreshed.
    assert {:ok, [first]} = Builds.on_push(ctx.repo, "main")
    assert_receive {:building, runner}, 5_000

    # Another push while it builds waits for it; other branches never refresh.
    Agent.update(head, fn _ -> {"2", "k2"} end)
    assert {:ok, []} = Builds.on_push(ctx.repo, "main")
    assert {:ok, []} = Builds.on_push(ctx.repo, "feature")
    assert Builds.get(ctx.org.id, first).behind

    # Tasks start from the newest ready build of their digest, not the one building.
    fetched = %{digests: %{"demo" => "d-demo"}}
    assert Builds.for_task(ctx.org, ctx.ada, ctx.repo, "demo", fetched).id == ctx.current.id

    # When it ends, the branch has moved on: the next refresh builds its head.
    send(runner, :go)
    assert_receive {:building, runner}, 5_000

    second =
      Repo.one!(from b in Build, where: b.contents == "k2" and b.status == "building")

    assert second.commit == String.duplicate("2", 40)
    send(runner, :go)
    wait_until(fn -> Builds.get(ctx.org.id, second.id).status == "failed" end)
    refute_receive {:building, _}, 200

    # A push of contents a ready build holds builds nothing.
    second |> Ecto.Changeset.change(status: "ready") |> Repo.update!()
    assert {:ok, []} = Builds.on_push(ctx.repo, "main")
  end

  defp stop_servers do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Bree.Agents.ServerSupervisor),
        do: DynamicSupervisor.terminate_child(Bree.Agents.ServerSupervisor, pid)
  end

  defp wait_until(fun, tries \\ 300) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end
end
