defmodule Bree.Workspaces do
  @moduledoc """
  What a task agent can do with its own environment (ADR 0022): check the
  workspace's definitions, build one of them from the workspace as it is, try
  a command in a throwaway sandbox of a build, and move into a new sandbox of
  a build. Outcomes that take a while reach the agent as messages from the
  core, sent as the person it was acting for when it asked.
  """
  require Logger
  alias Bree.{Agents, Audit, Builder, Builds, Repo, Runner, Substrate}
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Builds.Build
  alias Bree.Git.Repository
  alias Bree.Tasks.Task

  @definitions ".bree/environments"
  @output_limit 4_000
  @wake_deadline_ms 120_000

  @doc "The sandbox an agent runs in."
  def target(%{actor_name: actor, org_id: org_id}),
    do: {Repo.get!(Organization, org_id).atespace, actor}

  @doc "What the workspace's `.bree/environments/` holds: `%{name => text}`."
  def definitions(%Task{} = task) do
    agent = Bree.Tasks.agent!(task)

    with {:ok, archive} <- runner(Runner.archive_files(target(agent), %{paths: [@definitions]})),
         {:ok, files} <- untar(archive) do
      {:ok,
       for(
         {path, text} <- files,
         [_, name] <- [Regex.run(~r{^\.bree/environments/([^/]+)\.yml$}, path)],
         into: %{},
         do: {name, text}
       )}
    end
  end

  defp untar(archive) do
    case :erl_tar.extract({:binary, archive}, [:compressed, :memory]) do
      {:ok, files} -> {:ok, for({name, data} <- files, do: {to_string(name), data})}
      {:error, reason} -> {:error, "couldn't read the workspace's files: #{inspect(reason)}"}
    end
  end

  @doc "Checks the workspace's definitions with the builder's parser: each one's problems."
  def validate(%Task{} = task, name \\ nil) do
    with {:ok, defs} <- definitions(task),
         {:ok, defs} <- only(defs, name),
         {:ok, %{"environments" => envs}} <- builder(Builder.validate(defs)) do
      {:ok, envs}
    end
  end

  defp only(defs, nil) when defs == %{},
    do: {:error, "the workspace has no #{@definitions}/*.yml"}

  defp only(defs, nil), do: {:ok, defs}

  defp only(defs, name) do
    case Map.fetch(defs, name) do
      {:ok, text} -> {:ok, %{name => text}}
      :error -> {:error, "the workspace has no #{@definitions}/#{name}.yml"}
    end
  end

  @doc """
  Builds an environment from the workspace as it is: every file git tracks,
  with uncommitted changes. Returns the build; when it's not reused, its
  outcome reaches the agent as a message from the core.
  """
  def build(%Task{} = task, %Principal{} = principal, name, opts \\ []) do
    agent = Bree.Tasks.agent!(task)
    org = Repo.get!(Organization, task.org_id)
    repo = Repo.get!(Repository, task.repository_id)
    t = target(agent)

    with {:ok, archive} <- runner(Runner.archive_files(t, %{tracked: true})),
         {:ok, head} <- head(t),
         {:ok, stored} <- builder(Builder.put_archive(org.id, archive)),
         {:ok, name} <- Builds.pick_environment(stored.environments, name),
         true <- name != nil || {:error, "the workspace defines no environments"} do
      case Builds.from_workspace(org, principal, task, repo, name, stored, head, opts) do
        {:reused, build} ->
          {:ok, build, :reused}

        {:started, build} ->
          report_build(agent, principal, build)
          {:ok, build, :started}
      end
    end
  end

  defp head(target) do
    case runner(Runner.exec(target, %{command: "git rev-parse HEAD", timeout_s: 30})) do
      {:ok, %{"exit_code" => 0, "output" => out}} -> {:ok, String.trim(out)}
      {:ok, %{"output" => out}} -> {:error, "the workspace has no commit: #{String.trim(out)}"}
      error -> error
    end
  end

  # Waits for the build's outcome and tells the agent.
  @doc "Tells the agent of a resumed workspace build how it ends, as for a new one."
  def report_resumed(%Build{task_id: task_id, principal_id: principal_id} = build)
      when is_binary(task_id) do
    Repo.with_org(build.org_id, fn ->
      task = Repo.get!(Task, task_id)
      report_build(Bree.Tasks.agent!(task), Repo.get!(Principal, principal_id), build)
    end)
  end

  def report_resumed(_build), do: :ok

  defp report_build(agent, principal, %Build{id: id, org_id: org_id}) do
    background(org_id, fn ->
      Builds.subscribe(id)

      build =
        case Builds.get(org_id, id) do
          %Build{status: s} = b when s in ["ready", "failed"] -> b
          _ -> await_build(org_id, id)
        end

      Agents.send_message(agent, principal, build_outcome(build), "core")
    end)
  end

  defp await_build(org_id, id) do
    receive do
      {:build_event, ^id, %{event: e}} when e in ["ready", "failed"] -> Builds.get(org_id, id)
      {:build_event, ^id, _} -> await_build(org_id, id)
    end
  end

  @doc "How a build ended, for the agent that asked for it."
  def build_outcome(%Build{status: "ready"} = b) do
    """
    The #{b.environment} environment you built from your workspace is ready: build #{b.id}.
    #{steps(b)}
    Try a command in it with run_in_environment, or move into it with move_to_environment.
    """
  end

  def build_outcome(%Build{} = b) do
    """
    The #{b.environment} environment you built from your workspace failed: build #{b.id}.
    #{steps(b)}
    #{b.error}
    """
  end

  defp steps(%Build{steps: steps}) when map_size(steps) > 0 do
    "Steps: " <>
      Enum.map_join(Enum.sort(steps), ", ", fn {name, s} ->
        "#{name} #{s["status"]}" <> if(s["seconds"], do: " in #{round(s["seconds"])}s", else: "")
      end) <> "."
  end

  defp steps(_build), do: ""

  @doc """
  Runs `command` in a throwaway sandbox of a ready build, holding a copy of the
  workspace (its repository, tracked files and `carry`). The outcome reaches
  the agent as a message from the core.
  """
  def trial(%Task{} = task, %Principal{} = principal, build_id, command, carry, timeout_s) do
    agent = Bree.Tasks.agent!(task)

    with {:ok, build, source} <- ready_build(task, build_id) do
      org = Repo.get!(Organization, task.org_id)
      actor = "x-" <> suffix()

      Audit.record!(org.id, "environment.trial",
        principal_id: principal.id,
        agent_id: agent.id,
        subject: build,
        data: %{command: command, carry: carry, actor: actor}
      )

      background(org.id, fn ->
        result = run_trial(agent, org, source, actor, command, carry, timeout_s)
        Agents.send_message(agent, principal, trial_outcome(build, command, result), "core")
      end)

      {:ok, build}
    end
  end

  defp run_trial(agent, org, source, actor, command, carry, timeout_s) do
    Logger.metadata(org_id: org.id, agent_id: agent.id, actor: actor)
    t = {org.atespace, actor}

    try do
      with :ok <- create_actor(org.atespace, actor, source),
           {:ok, _} <- substrate(Substrate.put_egress_policy(org.atespace, actor, [])),
           {:ok, _} <-
             runner(
               wake(fn ->
                 Runner.copy_files(target(agent), t, %{repository: "whole", paths: carry})
               end)
             ) do
        runner(Runner.exec(t, %{command: command, timeout_s: timeout_s}))
      end
    after
      Substrate.delete_actor(org.atespace, actor)
    end
  end

  defp trial_outcome(build, command, {:ok, r}) do
    """
    `#{command}` in a sandbox of build #{build.id} (#{build.environment}) exited #{r["exit_code"] || "abnormally"}#{if r["timed_out"], do: " (timed out)", else: ""} after #{round(r["seconds"] || 0)}s. Output:
    #{tail(r["output"] || "")}
    """
  end

  defp trial_outcome(build, command, {:error, message}),
    do: "`#{command}` couldn't run in a sandbox of build #{build.id}: #{message}"

  @doc """
  Records that the agent moves into a new sandbox of a ready build when its
  run ends, carrying `carry` besides its repository, tracked files and session.
  """
  def request_move(%Task{} = task, %Principal{} = principal, build_id, carry) do
    agent = Bree.Tasks.agent!(task)

    with {:ok, build, _source} <- ready_build(task, build_id) do
      Agents.update_agent!(agent,
        pending_move: %{
          "build_id" => build.id,
          "carry" => carry,
          "principal_id" => principal.id
        }
      )

      Audit.record!(task.org_id, "agent.move_requested",
        principal_id: principal.id,
        agent_id: agent.id,
        subject: build,
        data: %{carry: carry}
      )

      {:ok, build}
    end
  end

  defp ready_build(task, build_id) do
    with %Build{} = build <- Builds.get(task.org_id, build_id || ""),
         true <- build.repository_id == task.repository_id do
      case Builds.template(build) do
        {:ok, source} -> {:ok, build, source}
        {:wait, why} -> {:error, why <> "; wait for it to be ready"}
        {:error, why} -> {:error, why}
      end
    else
      _ -> {:error, "no build #{build_id} of this task's repository"}
    end
  end

  @doc """
  Moves the agent into a new sandbox of its pending move's build. Called by its
  server when a run ends. Returns the new actor once the new sandbox has
  resumed the session, or why it couldn't; on error, the agent is untouched.
  """
  def move(agent, org, %{"build_id" => build_id, "carry" => carry}, session) do
    task = Repo.get_by!(Task, agent_id: agent.id)
    old = {org.atespace, agent.actor_name}
    actor = Agents.actor_name("task")
    new = {org.atespace, actor}
    Agents.update_agent!(agent, next_actor: actor)

    result =
      with {:ok, build, source} <- ready_build(task, build_id),
           {:ok, rules, config} <- session.(),
           :ok <- create_actor(org.atespace, actor, source),
           {:ok, _} <- substrate(Substrate.put_egress_policy(org.atespace, actor, rules)),
           {:ok, repository} <- copy_repository(old, new, carry),
           {:ok, _} <-
             runner(Runner.copy_session(old, new, agent.harness, config.cwd)),
           {:ok, info} <-
             runner(
               Runner.put_session(new, Map.put(config, :acp_session_id, agent.acp_session_id))
             ),
           true <-
             info["acp_session_id"] == agent.acp_session_id ||
               {:error, "the new sandbox opened another session"} do
        {:ok, build, actor, services(build), repository}
      end

    Agents.update_agent!(Repo.get!(Agents.Agent, agent.id), next_actor: nil)
    with {:error, _} <- result, do: Substrate.delete_actor(org.atespace, actor)
    result
  end

  # Only the repository's own work, the new sandbox fetching the rest from
  # origin; the whole repository when that can't be done.
  defp copy_repository(old, new, carry) do
    case wake(fn -> Runner.copy_files(old, new, %{repository: "local", paths: carry}) end) do
      {:ok, %{"repository" => %{}}} ->
        {:ok, "local"}

      {:ok, _} ->
        {:ok, "whole"}

      {:error, %{error: "repository_not_restored", message: why}} ->
        Logger.warning("moving the whole repository: #{why}")

        with {:ok, _} <-
               runner(Runner.copy_files(old, new, %{repository: "whole", paths: carry})),
             do: {:ok, "whole"}

      error ->
        runner(error)
    end
  end

  defp services(%Build{runtime: runtime}),
    do: runtime |> Kernel.||(%{}) |> Map.get("services", %{}) |> Map.keys() |> Enum.sort()

  @doc "What the agent hears once it has moved."
  def moved_message(build, carry, services) do
    """
    You've moved into a new sandbox of the #{build.environment} environment, build #{build.id}#{if build.commit, do: " (from #{String.slice(build.commit, 0, 12)})", else: ""}.
    Your session came with you, and so did the repository as it was: its branches, unpushed commits, latest stash, index and tracked files#{if carry == [], do: "", else: ", and: " <> Enum.join(carry, ", ")}. Nothing else did, and no process: #{if services == [], do: "this environment defines no services.", else: "the environment's services (#{Enum.join(services, ", ")}) run as the build started them."}
    The old sandbox is kept until this run ends; if it fails, you'll be moved back. Carry on with the work.
    """
  end

  defp create_actor(atespace, name, {template, tag}),
    do: created(Substrate.fork_actor(atespace, name, template, tag))

  defp create_actor(atespace, name, template),
    do: created(Substrate.create_actor(atespace, name, template))

  defp created({:ok, _}), do: :ok
  defp created({:error, %Substrate.Error{code: :already_exists}}), do: :ok
  defp created({:error, e}), do: {:error, "Substrate: #{e.message}"}

  # A new sandbox isn't reachable through the router at once.
  defp wake(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wake_deadline_ms

    case fun.() do
      {:error, %{status: s}} = error when s in [nil, 502, 503, 504] ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(1_000)
          wake(fun, deadline)
        else
          error
        end

      result ->
        result
    end
  end

  defp background(org_id, fun) do
    {:ok, _} =
      Elixir.Task.Supervisor.start_child(Bree.Builds.Supervisor, fn ->
        Repo.put_org(org_id)
        fun.()
      end)

    :ok
  end

  defp runner({:ok, r}), do: {:ok, r}
  defp runner({:error, %{message: m}}), do: {:error, "the sandbox: #{m}"}

  defp builder({:ok, r}), do: {:ok, r}

  defp builder({:error, %{body: %{"problems" => ps}} = e}) when is_list(ps),
    do: {:error, e.message <> ": " <> inspect(ps)}

  defp builder({:error, %{message: m}}), do: {:error, "the builder: #{m}"}

  defp substrate({:ok, r}), do: {:ok, r}
  defp substrate({:error, %{message: m}}), do: {:error, "Substrate: #{m}"}

  defp suffix, do: :crypto.strong_rand_bytes(8) |> Base.encode32(case: :lower, padding: false)

  defp tail(text) when byte_size(text) <= @output_limit, do: text
  defp tail(text), do: "…" <> binary_part(text, byte_size(text) - @output_limit, @output_limit)
end
