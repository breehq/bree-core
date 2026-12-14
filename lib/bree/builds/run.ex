defmodule Bree.Builds.Run do
  @moduledoc """
  Runs one build (ADRs 0016, 0023):

    1. bree-builder builds the image from the tree and reports its runtime;
    2. the image becomes a template, named by the build's key, and Substrate
       boots its golden snapshot;
    3. the warm stage: a sandbox from that template starts the warm services
       and runs the warm command, then is suspended and tagged;
    4. the build is ready, and workspaces fork from the tag.

  A build whose key matches a ready one reuses its template and tag.

  A build has one run among all core nodes: the one on the instance that
  holds its claim (ADR 0028). One warm stage runs per key, under a claim of
  its own. The warm sandbox is named after the epoch of the run that made it
  and recorded on the build, so the build's next owner can carry its warm
  command on.
  """
  require Logger
  alias Bree.{Builder, Builds, Claims, Runner, Substrate}

  @builder_audits ~w(build.step_egress build.tool_cache_written build.secrets_mounted)
  alias Bree.Builds.{Build, Template}
  alias Bree.Runtimes.Spec

  @golden_deadline_ms 15 * 60_000
  @wake_deadline_ms 120_000
  @warm_timeout_s 1800

  @doc "Starts the build's run here. A node without an instance leaves it to the sweep."
  def start(org, build, opts \\ []) do
    Task.Supervisor.start_child(Bree.Builds.Supervisor, fn -> run(org, build, opts) end,
      restart: :temporary
    )
  catch
    :exit, {:noproc, _} ->
      Logger.warning("build #{build.id} waits for a node to run it", build_id: build.id)
      {:ok, nil}
  end

  @doc """
  Stops a build: its job in the builder, its run here, and its warm sandbox.
  """
  def cancel(org, %Build{} = build) do
    _ = Builder.cancel_build(org.id, build.id)

    stop_here(build.id)
    owner = Claims.owner_node("build", build.id)
    if owner not in [nil, node()], do: :erpc.cast(owner, __MODULE__, :stop_here, [build.id])

    case Builds.mark_failed(build, "the build was cancelled") do
      {:ok, build} ->
        if build.warm_sandbox do
          Builds.forget_warm_sandbox(build, build.warm_sandbox)
          Substrate.delete_actor(org.atespace, build.warm_sandbox)
        end

        emit(build, %{event: "failed", error: build.error})
        build

      :stopped ->
        Builds.get(org.id, build.id)
    end
  end

  @doc false
  def stop_here(build_id) do
    case Registry.lookup(Bree.Builds.Runs, build_id) do
      [{pid, _}] -> Process.exit(pid, :kill)
      [] -> :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc false
  def run(org, %Build{} = build, opts \\ []) do
    Bree.Repo.put_org(org.id)
    {:ok, _} = Registry.register(Bree.Builds.Runs, build.id, org.id)

    Logger.metadata(
      org_id: org.id,
      environment: build.environment,
      build_id: build.id,
      tree: build.tree
    )

    case Claims.acquire("build", build.id, org.id) do
      {:ok, claim} ->
        Claims.hold(claim)
        Runner.put_epoch(claim.epoch)

        try do
          owned(org, build, opts[:resume] == true)
        after
          Claims.release(claim)
        end

      :taken ->
        Logger.info("another instance runs this build")
    end
  end

  defp owned(org, build, resumed?) do
    # A resumed build's warm sandbox may be left over, half warmed.
    Process.put(:bree_build_resumed, resumed?)
    Logger.info("build started")

    result =
      try do
        steps(org, build)
      rescue
        e in Claims.Lost ->
          reraise e, __STACKTRACE__

        e ->
          Logger.error(Exception.format(:error, e, __STACKTRACE__))
          {:error, build, "the build crashed: #{Exception.message(e)}"}
      end

    case result do
      {:ok, build} ->
        Logger.info("build ready", template: build.template, warm_tag: build.warm_tag)
        emit(build, %{event: "ready", template: build.template, warm_tag: build.warm_tag})

      {:error, build, message} ->
        Logger.warning("build failed: #{message}")

        with {:ok, build} <- Builds.mark_failed(build, message),
             do: emit(build, %{event: "failed", message: message})

      :stopped ->
        Logger.info("the build ended while it ran; stopping")
    end
  end

  defp steps(org, build) do
    with {:ok, build} <- image(org, build),
         {:ok, spec} <- base_spec(build),
         key = key(build, spec),
         {:ok, build} <- Builds.advance(build, key: key) do
      warm_once(org, build, spec, key)
    end
  end

  # Builds of one key share a template and warm sandbox: one warms, the
  # others wait for it and reuse what it made.
  defp warm_once(org, build, spec, key) do
    case Builds.ready_with_key(org.id, key) do
      %Build{template: template, warm_tag: tag} ->
        discard_warm(org.atespace, build)
        emit(build, %{event: "reused", template: template, warm_tag: tag})
        Builds.mark_ready(build, template: template, warm_tag: tag)

      nil ->
        # One build of a key warms at a time: on this node by the registry,
        # among nodes by the claim.
        with {:ok, _} <- Registry.register(Bree.Builds.Warming, {org.id, key}, build.id),
             {:ok, claim} <- Claims.acquire("warm", "#{org.id}/#{key}", org.id) do
          Claims.hold(claim)

          try do
            with {:ok, build} <- Builds.advance(build, status: "warming") do
              emit(build, %{event: "warming"})
              warm(org, build, spec, key)
            end
          after
            Claims.release(claim)
            Registry.unregister(Bree.Builds.Warming, {org.id, key})
          end
        else
          taken ->
            if Process.get(:bree_build_waiting) != key do
              Process.put(:bree_build_waiting, key)
              Logger.info("waiting for another build of the same image and runtime to warm")
            end

            case taken do
              {:error, {:already_registered, other}} ->
                ref = Process.monitor(other)

                receive do
                  {:DOWN, ^ref, :process, _, _} -> :ok
                end

              :taken ->
                Registry.unregister(Bree.Builds.Warming, {org.id, key})
                Process.sleep(poll_ms())
            end

            with {:ok, build} <- Builds.advance(build, []), do: warm_once(org, build, spec, key)
        end
    end
  end

  defp executor_idle(org_id) do
    case Builds.settings(org_id).executor_idle_minutes do
      nil -> 0
      minutes -> minutes * 60
    end
  end

  # Builds of the default branch that no task started write tool caches
  # (ADR 0023) and receive mounted secrets (ADR 0025).
  defp trusted?(%Build{task_id: nil, ref: "refs/heads/" <> branch}, %{default_branch: branch}),
    do: true

  defp trusted?(_build, _repo), do: false

  defp image(org, build) do
    repo = Bree.Repo.get(Bree.Git.Repository, build.repository_id)
    trusted = repo != nil and trusted?(build, repo)

    request = %{
      environment: build.environment,
      tree: build.tree,
      build: build.id,
      trusted: trusted,
      secrets: Bree.Builds.Secrets.for_build(build, repo && repo.path, trusted),
      no_cache: build.options["no_cache"] == true,
      rerun: build.options["rerun"] || [],
      executor_idle_seconds: executor_idle(build.org_id)
    }

    case Builder.build(org.id, request, &builder_event(build, &1)) do
      {:ok, %{"event" => "built", "image" => image, "runtime" => runtime} = built} ->
        network = built["network"]

        case Bree.Network.check_environment(build.org_id, build.environment, network) do
          :ok -> Builds.advance(build, image: image, runtime: runtime, network: network)
          {:error, message} -> {:error, build, message}
        end

      {:ok, %{"event" => "failed", "message" => message}} ->
        withheld = Bree.Builds.Secrets.withheld(build, repo && repo.path, trusted)
        {:error, build, message <> withheld_hint(build, withheld)}

      {:error, %{body: %{"problems" => problems}} = e} ->
        {:error, build, e.message <> ": " <> Enum.map_join(problems, "; ", &problem/1)}

      {:error, e} ->
        {:error, build, e.message}
    end
  end

  defp problem(%{"path" => p, "message" => m}) when p not in [nil, ""], do: "#{p}: #{m}"
  defp problem(%{"message" => m}), do: m

  defp builder_event(build, %{"event" => "step", "step" => step} = e) do
    Builds.put_step(build, step, Map.take(e, ["status", "seconds"]))
    emit(build, e)
  end

  defp builder_event(build, %{"event" => "log"} = e), do: emit(build, e)

  # What the build did that the audit log keeps (rule 8), attributed to the build's principal.
  defp builder_event(build, %{"event" => "audit", "action" => action, "data" => data})
       when action in @builder_audits and is_map(data) do
    Bree.Audit.record!(build.org_id, action,
      principal_id: build.principal_id,
      subject: build,
      data: data
    )
  end

  defp builder_event(build, %{"event" => "audit", "action" => action}) do
    Logger.warning("ignored an unknown audit action from the builder: #{inspect(action)}",
      build_id: build.id
    )
  end

  defp builder_event(_build, _e), do: :ok

  defp base_spec(build) do
    case Spec.current() do
      {:ok, spec} -> {:ok, spec}
      {:error, error} -> {:error, build, error}
    end
  end

  # What the template and warm tag depend on: the image, its runtime and the install's sandbox spec.
  defp key(build, spec) do
    :crypto.hash(
      :sha256,
      [build.image, 0, spec.digest, 0, :erlang.term_to_binary(build.runtime, [:deterministic])]
    )
    |> Base.encode16(case: :lower)
  end

  defp warm(org, build, spec, key) do
    template = "env-" <> binary_part(key, 0, 12)
    atespace = org.atespace

    with {:ok, :ok} <- substrate(build, Substrate.create_atespace(atespace)),
         {:ok, :ok} <-
           substrate(
             build,
             template_created(
               Substrate.create_actor_template(
                 atespace,
                 template,
                 Template.build(spec.template, build.image, build.runtime)
               )
             )
           ),
         :ok <- golden(build, atespace, template) do
      case warm_stage_of(build.runtime) do
        nil ->
          with {:ok, build} <- warm_sandbox(build, atespace, key) do
            try do
              check_only(build, atespace, template, build.warm_sandbox)
            after
              discard_warm(atespace, build)
            end
          end

        warm ->
          with {:ok, build} <- warm_sandbox(build, atespace, key) do
            try do
              warm_stage(build, atespace, template, build.warm_sandbox, key, warm)
            after
              discard_warm(atespace, build)
            end
          end
      end
    end
  end

  # The sandbox the warm stage runs in. A resumed build keeps the one its last
  # run made when that sandbox's runner can say how the warm command went;
  # otherwise the stage starts over in a new one.
  defp warm_sandbox(build, atespace, key) do
    cond do
      build.warm_sandbox && Process.get(:bree_build_resumed) &&
          Runner.resumable?({atespace, build.warm_sandbox}) ->
        Logger.info("carrying on in the warm sandbox #{build.warm_sandbox}")
        {:ok, build}

      true ->
        discard_warm(atespace, build)
        [%Claims.Claim{epoch: epoch} | _] = Enum.filter(Claims.held(), &(&1.kind == "build"))
        Builds.advance(build, warm_sandbox: "warm-#{binary_part(key, 0, 12)}-#{epoch}")
    end
  end

  defp discard_warm(_atespace, %Build{warm_sandbox: nil}), do: :ok

  defp discard_warm(atespace, %Build{warm_sandbox: sandbox} = build) do
    Builds.forget_warm_sandbox(build, sandbox)
    Substrate.delete_actor(atespace, sandbox)
    :ok
  end

  # Templates are named by what they're made of, so one that exists is this one.
  defp template_created({:error, %Substrate.Error{code: :already_exists}}), do: {:ok, :ok}
  defp template_created(result), do: result

  defp golden(build, atespace, template) do
    deadline = now_ms() + @golden_deadline_ms
    emit(build, %{event: "template", template: template})
    poll_golden(build, atespace, template, deadline)
  end

  defp poll_golden(build, atespace, template, deadline) do
    case Substrate.get_actor_template(atespace, template) do
      {:ok, %{golden_tag: tag}} when is_binary(tag) ->
        :ok

      {:ok, %{error: error}} when is_binary(error) ->
        {:error, build, "the workspace template failed to boot: #{explain(error)}"}

      _ ->
        if now_ms() > deadline do
          {:error, build, "the workspace template wasn't ready after 15 minutes"}
        else
          Process.sleep(poll_ms())
          poll_golden(build, atespace, template, deadline)
        end
    end
  end

  # Image services start with every workspace, so a build with any is warmed:
  # its snapshot is taken only once they're ready (ADR 0021).
  defp warm_stage_of(%{"warm" => warm}) when is_map(warm), do: warm

  defp warm_stage_of(runtime) do
    if image_services(runtime) == %{}, do: nil, else: %{"services" => [], "run" => nil}
  end

  defp withheld_hint(_build, []), do: ""

  defp withheld_hint(build, names) do
    flags = Enum.map_join(names, " ", &"--secret #{&1}")

    ". This build didn't receive #{Enum.join(names, ", ")}. An owner can approve " <>
      "#{if length(names) == 1, do: "it", else: "them"} for every build of the " <>
      "#{build.environment} environment: bree builds approve #{build.id} #{flags}"
  end

  defp image_services(runtime),
    do:
      for(
        {name, %{"image" => i} = s} <- runtime["services"] || %{},
        is_binary(i),
        into: %{},
        do: {name, s}
      )

  # The warm stage's services: those it names, which the runner starts, and every image service, which it waits for.
  defp warm_services(runtime, warm) do
    named = Map.take(runtime["services"] || %{}, warm["services"] || [])

    for {name, service} <- Map.merge(named, image_services(runtime)), into: %{} do
      keys = if service["image"], do: ["ready", "port"], else: ["run", "ready", "port", "env"]
      {name, service |> Map.take(keys) |> Map.reject(fn {_, v} -> v in [nil, ""] end)}
    end
  end

  defp warm_stage(build, atespace, template, sandbox, key, warm) do
    target = {atespace, sandbox}
    services = warm_services(build.runtime, warm)
    tag = "warm-" <> binary_part(key, 0, 12)

    with {:ok, _} <- create_sandbox(build, atespace, sandbox, template),
         {:ok, _} <-
           runner(
             build,
             "starting services",
             wake(fn ->
               unless_crashed(atespace, sandbox, fn -> Runner.start_services(target, services) end)
             end)
           )
           |> crashed(build, atespace, sandbox),
         :ok <- git_check(build, target),
         {:ok, result} <- warm_run(build, target, warm["run"]),
         :ok <- warm_result(build, result),
         {:ok, _} <- substrate(build, Substrate.suspend_actor(atespace, sandbox, :sync)),
         {:ok, :ok} <- substrate(build, Substrate.create_tag(atespace, tag, sandbox)),
         :ok <- tag_ready(build, atespace, tag, now_ms() + @golden_deadline_ms) do
      Builds.mark_ready(build, template: template, warm_tag: tag)
    end
  end

  # A build with no warm stage still boots its image once, for the checks every workspace needs.
  defp check_only(build, atespace, template, sandbox) do
    with {:ok, _} <- create_sandbox(build, atespace, sandbox, template),
         :ok <- git_check(build, {atespace, sandbox}) |> crashed(build, atespace, sandbox) do
      Builds.mark_ready(build, template: template, warm_tag: nil)
    end
  end

  # Tasks check out their repository with the image's own git; the agent layer at /opt/bree ships none.
  @git_check ~S"""
  IFS=:
  for dir in $PATH; do
    case "$dir" in /opt/bree|/opt/bree/*) continue ;; esac
    if [ -f "$dir/git" ] && [ -x "$dir/git" ]; then exit 0; fi
  done
  exit 1
  """

  @no_git "the environment's image has no git: tasks check out the repository with it; " <>
            "use a base image that includes git or install it in a step"

  defp git_check(build, target) do
    case wake(fn -> Runner.exec(target, %{command: @git_check, timeout_s: 60}) end) do
      {:ok, %{"exit_code" => 0}} ->
        :ok

      {:ok, %{"interrupted" => true}} ->
        {:error, build, "the warm sandbox restarted; build again"}

      {:ok, _} ->
        {:error, build, @no_git}

      {:error, %{message: m}} ->
        {:error, build, "checking for git in the warm sandbox: #{m}"}
    end
  end

  defp create_sandbox(build, atespace, sandbox, template) do
    case Substrate.create_actor(atespace, sandbox, template) do
      {:error, %Substrate.Error{code: :already_exists}} -> {:ok, :exists}
      result -> substrate(build, result)
    end
  end

  defp warm_run(_build, _target, nil), do: {:ok, %{"exit_code" => 0}}

  defp warm_run(build, target, command) do
    emit(build, %{event: "step", step: "warm", status: "running"})

    runner(
      build,
      "running warm",
      Runner.exec(
        target,
        %{command: "set -e\n" <> command, timeout_s: @warm_timeout_s},
        "warm-" <> build.id
      )
    )
  end

  defp warm_result(build, %{"exit_code" => 0} = result) do
    if result["output"] not in [nil, ""],
      do: emit(build, %{event: "log", step: "warm", output: result["output"]})

    emit(build, %{event: "step", step: "warm", status: "done", seconds: result["seconds"]})
    :ok
  end

  defp warm_result(build, %{"interrupted" => true}) do
    emit(build, %{event: "step", step: "warm", status: "failed"})
    {:error, build, "the warm sandbox restarted while warm ran; build again"}
  end

  defp warm_result(build, result) do
    output = result["output"] || ""
    emit(build, %{event: "log", step: "warm", output: output})
    emit(build, %{event: "step", step: "warm", status: "failed"})

    tail = output |> String.slice(-2000, 2000) |> String.trim()

    {:error, build,
     "warm exited with #{result["exit_code"]}" <> if(tail == "", do: "", else: ":\n" <> tail)}
  end

  defp tag_ready(build, atespace, tag, deadline) do
    case Substrate.get_tag(atespace, tag) do
      {:ok, %{ready: true}} ->
        :ok

      _ ->
        if now_ms() > deadline do
          {:error, build, "the warm snapshot wasn't stored after 15 minutes"}
        else
          Process.sleep(poll_ms())
          tag_ready(build, atespace, tag, deadline)
        end
    end
  end

  # A new sandbox isn't reachable through the router at once.
  defp wake(fun, deadline \\ nil) do
    deadline = deadline || now_ms() + @wake_deadline_ms

    case fun.() do
      {:error, %{status: status}} = error when status in [nil, 502, 503, 504] ->
        if now_ms() < deadline do
          Process.sleep(1_000)
          wake(fun, deadline)
        else
          error
        end

      result ->
        result
    end
  end

  # A crashed sandbox's runner never answers; stop waiting for it.
  defp unless_crashed(atespace, sandbox, fun) do
    case Substrate.get_actor(atespace, sandbox) do
      {:ok, %{state: :crashed}} -> {:error, %{status: 500, message: "the warm sandbox crashed"}}
      _ -> fun.()
    end
  end

  # A sandbox that crashed says why better than its runner's silence does.
  defp crashed({:error, build, message}, _build, atespace, sandbox) do
    case Substrate.get_actor(atespace, sandbox) do
      {:ok, %{state: :crashed, crash_message: crash}} when is_binary(crash) ->
        {:error, build, explain(crash)}

      _ ->
        {:error, build, message}
    end
  end

  defp crashed(result, _build, _atespace, _sandbox), do: result

  # Substrate names the container that failed; for an image service, say which service it is.
  defp explain(message) do
    case Regex.run(~r/"service-([a-z0-9-]+)"/, message) do
      [_, name] ->
        "the service #{name} stopped before the workspace was snapshotted. " <>
          "An image's entrypoint often needs capabilities (services.#{name}.capabilities), " <>
          "and its output is in the logs. Substrate said: #{message}"

      nil ->
        message
    end
  end

  defp substrate(_build, {:ok, result}), do: {:ok, result}
  defp substrate(build, {:error, %{message: m}}), do: {:error, build, "Substrate: #{m}"}

  defp runner(_build, _what, {:ok, result}), do: {:ok, result}

  defp runner(build, what, {:error, %{message: m}}),
    do: {:error, build, "#{what} in the warm sandbox: #{m}"}

  defp emit(%Build{id: id} = build, event) do
    Builds.broadcast(id, event)

    unless (event[:event] || event["event"]) == "log" do
      Bree.Activity.publish(
        build.org_id,
        "build",
        Map.new(event, fn {k, v} -> {to_string(k), v} end)
        |> Map.take(~w(event step status seconds error message template))
        |> Map.merge(%{
          "build_id" => id,
          "environment" => build.environment,
          "task_id" => build.task_id
        })
      )
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
  defp poll_ms, do: Application.get_env(:bree, Bree.Runtimes)[:poll_ms] || 3_000
end
