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
  """
  require Logger
  alias Bree.{Builder, Builds, Runner, Substrate}

  @builder_audits ~w(build.step_egress build.tool_cache_written build.secrets_mounted)
  alias Bree.Builds.{Build, Template}
  alias Bree.Runtimes.Spec

  @golden_deadline_ms 15 * 60_000
  @wake_deadline_ms 120_000
  @warm_timeout_s 1800

  def start(org, build, opts \\ []) do
    Task.Supervisor.start_child(Bree.Builds.Supervisor, fn -> run(org, build, opts) end,
      restart: :temporary
    )
  end

  @doc """
  Stops a build: its job in the builder, its run here, and its warm sandbox.
  """
  def cancel(org, %Build{} = build) do
    _ = Builder.cancel_build(org.id, build.id)

    case Registry.lookup(Bree.Builds.Runs, build.id) do
      [{pid, _}] -> Process.exit(pid, :kill)
      [] -> :ok
    end

    if build.key,
      do: Substrate.delete_actor(org.atespace, "warm-" <> binary_part(build.key, 0, 12))

    build = Builds.mark_failed(build, "the build was cancelled")
    emit(build, %{event: "failed", error: build.error})
    build
  end

  @doc false
  def run(org, %Build{} = build, opts \\ []) do
    Bree.Repo.put_org(org.id)
    {:ok, _} = Registry.register(Bree.Builds.Runs, build.id, nil)
    # A resumed build's warm sandbox may be left over, half warmed.
    Process.put(:bree_build_resumed, opts[:resume] == true)

    Logger.metadata(
      org_id: org.id,
      environment: build.environment,
      build_id: build.id,
      tree: build.tree
    )

    Logger.info("build started")

    result =
      try do
        steps(org, build)
      rescue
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
        build = Builds.mark_failed(build, message)
        emit(build, %{event: "failed", message: message})
    end

    Builds.follow_branch(Builds.get(build.org_id, build.id))
  end

  defp steps(org, build) do
    with {:ok, build} <- image(org, build),
         {:ok, spec} <- base_spec(build) do
      key = key(build, spec)
      build = Builds.update!(build, key: key)
      warm_once(org, build, spec, key)
    end
  end

  # Builds of one key share a template and warm sandbox: one warms, the
  # others wait for it and reuse what it made.
  defp warm_once(org, build, spec, key) do
    case Builds.ready_with_key(org.id, key) do
      %Build{template: template, warm_tag: tag} ->
        emit(build, %{event: "reused", template: template, warm_tag: tag})
        {:ok, Builds.mark_ready(build, template: template, warm_tag: tag)}

      nil ->
        case Registry.register(Bree.Builds.Warming, {org.id, key}, build.id) do
          {:ok, _} ->
            build = Builds.update!(build, status: "warming")
            emit(build, %{event: "warming"})
            warm(org, build, spec, key)

          {:error, {:already_registered, other}} ->
            Logger.info("waiting for another build of the same image and runtime to warm")
            ref = Process.monitor(other)

            receive do
              {:DOWN, ^ref, :process, _, _} -> warm_once(org, build, spec, key)
            end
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
      {:ok, %{"event" => "built", "image" => image, "runtime" => runtime}} ->
        {:ok, Builds.update!(build, image: image, runtime: runtime, steps: steps_of(build.id))}

      {:ok, %{"event" => "failed", "message" => message}} ->
        {:error, Builds.update!(build, steps: steps_of(build.id)), message}

      {:error, %{body: %{"problems" => problems}} = e} ->
        {:error, build, e.message <> ": " <> Enum.map_join(problems, "; ", &problem/1)}

      {:error, e} ->
        {:error, build, e.message}
    end
  end

  defp problem(%{"path" => p, "message" => m}) when p not in [nil, ""], do: "#{p}: #{m}"
  defp problem(%{"message" => m}), do: m

  # Step results are kept in the process until the image is built.
  defp builder_event(build, %{"event" => "step", "step" => step} = e) do
    steps = Process.get({:steps, build.id}, %{})
    Process.put({:steps, build.id}, Map.put(steps, step, Map.take(e, ["status", "seconds"])))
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

  defp steps_of(build_id), do: Process.get({:steps, build_id}, %{})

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
          {:ok, Builds.mark_ready(build, template: template, warm_tag: nil)}

        warm ->
          actor = "warm-" <> binary_part(key, 0, 12)

          try do
            warm_stage(build, atespace, template, actor, key, warm)
          after
            Substrate.delete_actor(atespace, actor)
          end
      end
    end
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

  defp warm_stage(build, atespace, template, actor, key, warm) do
    target = {atespace, actor}
    services = warm_services(build.runtime, warm)
    tag = "warm-" <> binary_part(key, 0, 12)

    if Process.get(:bree_build_resumed), do: Substrate.delete_actor(atespace, actor)

    with {:ok, _} <- create_actor(build, atespace, actor, template),
         {:ok, _} <-
           runner(
             build,
             "starting services",
             wake(fn ->
               unless_crashed(atespace, actor, fn -> Runner.start_services(target, services) end)
             end)
           )
           |> crashed(build, atespace, actor),
         {:ok, result} <- warm_run(build, target, warm["run"]),
         :ok <- warm_result(build, result),
         {:ok, _} <- substrate(build, Substrate.suspend_actor(atespace, actor, :sync)),
         {:ok, :ok} <- substrate(build, Substrate.create_tag(atespace, tag, actor)),
         :ok <- tag_ready(build, atespace, tag, now_ms() + @golden_deadline_ms) do
      {:ok, Builds.mark_ready(build, template: template, warm_tag: tag)}
    end
  end

  defp create_actor(build, atespace, actor, template) do
    case Substrate.create_actor(atespace, actor, template) do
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
      Runner.exec(target, %{command: "set -e\n" <> command, timeout_s: @warm_timeout_s})
    )
  end

  defp warm_result(build, %{"exit_code" => 0} = result) do
    if result["output"] not in [nil, ""],
      do: emit(build, %{event: "log", step: "warm", output: result["output"]})

    emit(build, %{event: "step", step: "warm", status: "done", seconds: result["seconds"]})
    :ok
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

  # A crashed actor's runner never answers; stop waiting for it.
  defp unless_crashed(atespace, actor, fun) do
    case Substrate.get_actor(atespace, actor) do
      {:ok, %{state: :crashed}} -> {:error, %{status: 500, message: "the warm sandbox crashed"}}
      _ -> fun.()
    end
  end

  # An actor that crashed says why better than its runner's silence does.
  defp crashed({:error, build, message}, _build, atespace, actor) do
    case Substrate.get_actor(atespace, actor) do
      {:ok, %{state: :crashed, crash_message: crash}} when is_binary(crash) ->
        {:error, build, explain(crash)}

      _ ->
        {:error, build, message}
    end
  end

  defp crashed(result, _build, _atespace, _actor), do: result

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

  defp emit(%Build{id: id}, event), do: Builds.broadcast(id, event)

  defp now_ms, do: System.monotonic_time(:millisecond)
  defp poll_ms, do: Application.get_env(:bree, Bree.Runtimes)[:poll_ms] || 3_000
end
