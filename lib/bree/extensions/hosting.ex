defmodule Bree.Extensions.Hosting do
  @moduledoc """
  Extensions Bree builds and runs (ADR 0030). An owner names the
  organization's extensions repository and the environment that builds it.
  The environment defines a command service, `extension-worker`, that serves
  the repository's extensions on a port (`bree-extension host`).

  A push to the default branch records its head and who pushed it. Once a
  build of the head is ready, a deploy lists and describes the extensions in
  a throwaway sandbox of the build, and records a version of each one that
  changed, by its own digest (`Bree.Extensions.SourceDigest`): an extension
  whose files didn't change keeps its version and worker. Each new version
  runs in a worker of its own, a sandbox forked from the build that serves
  that extension alone, reached only through its
  runner (`Bree.Runner.proxy/6`). A version that needs nothing new goes live
  once its worker is ready, if a member pushed or merged the head; any other
  waits for an owner's approval. Idle workers are suspended: a request
  resumes them. Workers of versions that are no longer live are retired,
  suspended once what they were sent is done, and deleted after a grace.
  """

  import Ecto.Query
  require Logger

  alias Bree.{Audit, Builds, Repo, Runner, Substrate}
  alias Bree.Scope
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Agents.Provisioner
  alias Bree.Builds.Build
  alias Bree.Extensions

  alias Bree.Extensions.{
    Approvals,
    Extension,
    Host,
    HostedWorker,
    Manifest,
    SourceDigest,
    Version
  }

  alias Bree.Git.Repository
  alias Bree.Jobs

  @service "extension-worker"
  @describe_timeout_ms 30_000
  @suspend_wait_ms 10_000
  @suspend_poll_ms 20
  @stale_suspending_s 60
  @stale_in_flight_s 600

  ## Configuration

  @doc """
  Makes `path` the organization's extensions repository, built in
  `environment`, for an owner. Its head deploys now: with nobody recorded as
  having merged it, every version waits for an owner's approval.
  """
  def configure(scope, path, environment \\ "extensions")

  def configure(%Scope{principal: %{role: "owner", kind: "human"} = owner, org: org}, path, env)
      when is_binary(path) and is_binary(env) do
    with :ok <- valid_environment(env),
         {:ok, repo} <- Bree.Git.get_repository(org.id, path) do
      Repo.with_org(org.id, fn ->
        {existing, write} =
          case Repo.get_by(Host, org_id: org.id) do
            nil -> {%Host{id: UUIDv7.generate(), org_id: org.id}, &Repo.insert!/1}
            host -> {host, &Repo.update!/1}
          end

        host =
          existing
          |> Ecto.Changeset.change(
            repository_id: repo.id,
            environment: env,
            head_commit: nil,
            head_contents: nil,
            head_pushed_by_id: nil,
            status: "waiting",
            error: nil,
            configured_by_id: owner.id
          )
          |> write.()

        Audit.record!(org.id, "extension.hosting_configured",
          principal_id: owner.id,
          subject: host,
          data: %{repository: repo.path, environment: env}
        )

        Jobs.enqueue(Jobs.ExtensionHostSync.for(host))
        {:ok, host}
      end)
    end
  end

  def configure(%Scope{}, _path, _env), do: {:error, :not_an_owner}

  defp valid_environment(env) do
    if Regex.match?(~r/^[a-z0-9][a-z0-9-]{0,39}$/, env),
      do: :ok,
      else: {:error, "#{inspect(env)} isn't an environment name"}
  end

  @doc "Stops deploying from the extensions repository, for an owner. Running versions keep running."
  def disable(%Scope{principal: %{role: "owner", kind: "human"} = owner, org: org}) do
    Repo.with_org(org.id, fn ->
      case Repo.get_by(Host, org_id: org.id) do
        nil ->
          {:error, :not_found}

        host ->
          Repo.delete!(host)

          Audit.record!(org.id, "extension.hosting_disabled",
            principal_id: owner.id,
            subject: host
          )

          :ok
      end
    end)
  end

  def disable(%Scope{}), do: {:error, :not_an_owner}

  @doc "The organization's extensions repository and its deploy, as a map, or nil."
  def show(%Scope{org: org}) do
    Repo.with_org(org.id, fn ->
      with %Host{} = host <- Repo.get_by(Host, org_id: org.id) do
        repo = Repo.get(Repository, host.repository_id)

        workers =
          Repo.all(
            from w in HostedWorker,
              join: v in Version,
              on: v.id == w.version_id,
              join: e in Extension,
              on: e.id == v.extension_id,
              where: w.org_id == ^org.id and w.status != "deleted",
              order_by: [e.name, desc: w.inserted_at],
              select: %{
                extension: e.name,
                version: v.digest,
                version_status: v.status,
                sandbox: w.sandbox_name,
                status: w.status,
                error: w.error,
                suspended: not is_nil(w.suspended_at),
                last_active_at: w.last_active_at
              }
          )

        %{
          repository: repo && repo.path,
          environment: host.environment,
          status: host.status,
          error: host.error,
          head_commit: host.head_commit,
          deployed_build_id: host.deployed_build_id,
          workers: workers
        }
      end
    end)
  end

  ## The head

  @doc """
  After a push to `branch` of `repo`: if it's the default branch of the
  organization's extensions repository, records its head and who pushed it,
  and deploys the head's build once there is one.
  """
  def pushed(%Repository{} = repo, branch, delivery_id) do
    with %Host{} = host <- host_for(repo),
         true <- branch == repo.default_branch,
         {:ok, fetched} <- Bree.Git.fetch(repo, branch) do
      pusher = pusher(repo.org_id, delivery_id, fetched.commit)
      advance_head(host, fetched, pusher)
    else
      {:error, e} -> {:error, e}
      _ -> :ok
    end
  end

  @doc "Records the default branch's head as it is now, with nobody as its pusher."
  def sync(%Host{} = host) do
    repo = Repo.get!(Repository, host.repository_id)

    with {:ok, fetched} <- Bree.Git.fetch(repo, repo.default_branch) do
      # An owner naming the repository asks for its head, so a failed build of it is tried again.
      Builds.on_push(repo, repo.default_branch, retry_failed: true)
      advance_head(host, fetched, nil)
    end
  end

  defp advance_head(host, fetched, pusher) do
    contents = get_in(fetched, [:contents, host.environment])

    host =
      Repo.update!(
        Ecto.Changeset.change(host,
          head_commit: fetched.commit,
          head_contents: contents,
          head_pushed_by_id: pusher,
          status: if(contents, do: "waiting", else: "failed"),
          error:
            if(contents,
              do: nil,
              else: "the repository's default branch has no #{host.environment} environment"
            )
        )
      )

    if build = ready_build(host), do: Jobs.enqueue(Jobs.ExtensionDeploy.for(build))
    :ok
  end

  # The member who pushed: the push's sender when GitHub says it's a person
  # who is a member, and the push is the head's. An extension's commit, a bot
  # or someone outside the organization is nobody.
  defp pusher(_org_id, nil, _commit), do: nil

  defp pusher(org_id, delivery_id, commit) do
    event =
      Repo.one(
        from e in Bree.Events.Event,
          where:
            e.org_id == ^org_id and e.source == "github" and e.type == "push" and
              e.source_delivery_id == ^delivery_id,
          limit: 1
      )

    with %{payload: %{"after" => ^commit}, causation: causation} <- event,
         %{"kind" => "human", "member" => true, "id" => id} <- causation["principal"],
         nil <- causation["extension"] do
      id
    else
      _ -> nil
    end
  end

  defp host_for(%Repository{id: id, org_id: org_id}) do
    Repo.one(from h in Host, where: h.org_id == ^org_id and h.repository_id == ^id)
  end

  defp ready_build(%Host{head_contents: nil}), do: nil

  defp ready_build(host) do
    Repo.one(
      from b in Build,
        where:
          b.org_id == ^host.org_id and b.repository_id == ^host.repository_id and
            b.environment == ^host.environment and b.contents == ^host.head_contents and
            b.status == "ready" and is_nil(b.task_id),
        order_by: [desc: b.finished_at],
        limit: 1
    )
  end

  @doc "A build ended: one of the extensions repository's head deploys, or its failure is the host's."
  def build_finished(%Build{task_id: nil, contents: contents} = build) when is_binary(contents) do
    Repo.with_org(build.org_id, fn ->
      with %Host{} = host <-
             Repo.one(
               from h in Host,
                 where:
                   h.org_id == ^build.org_id and h.repository_id == ^build.repository_id and
                     h.environment == ^build.environment and h.head_contents == ^build.contents
             ) do
        case build.status do
          "ready" ->
            Jobs.enqueue(Jobs.ExtensionDeploy.for(build))

          "failed" ->
            Repo.update!(
              Ecto.Changeset.change(host,
                status: "failed",
                error:
                  "the build of #{String.slice(build.commit || "", 0, 12)} failed: #{build.error}"
              )
            )

          _ ->
            :ok
        end
      end

      :ok
    end)
  end

  def build_finished(_build), do: :ok

  ## Deploy

  @doc """
  Deploys a ready build of the head: describes its extensions and records a
  version of each that changed, each with a worker to start. A build that is
  no longer the head's does nothing.
  """
  def deploy(org_id, build_id) do
    with %Build{status: "ready"} = build <- Repo.get(Build, build_id),
         %Host{} = host <- current_host(build),
         org = Repo.get!(Organization, org_id),
         {:ok, spec} <- worker_service(build),
         _ = Repo.update!(Ecto.Changeset.change(host, status: "deploying", error: nil)),
         {:ok, manifests} <- describe_build(org, build, spec),
         {:ok, digested} <- digest(org, build, manifests) do
      record(org, build, digested)
    else
      nil ->
        :ok

      %Build{} ->
        :ok

      {:error, message} when is_binary(message) ->
        fail_host(org_id, build_id, message)
        {:error, message}

      {:error, e} ->
        fail_host(org_id, build_id, inspect(e))
        {:error, e}
    end
  end

  defp current_host(%Build{contents: nil}), do: nil

  defp current_host(build) do
    Repo.one(
      from h in Host,
        where:
          h.org_id == ^build.org_id and h.repository_id == ^build.repository_id and
            h.environment == ^build.environment and h.head_contents == ^build.contents
    )
  end

  defp fail_host(org_id, build_id, message) do
    build = Repo.get(Build, build_id)

    if host = build && current_host(build) do
      Repo.update!(Ecto.Changeset.change(host, status: "failed", error: message))
    end

    Logger.error("deploying extensions failed: #{message}", org_id: org_id, build_id: build_id)
  end

  defp worker_service(build) do
    case get_in(build.runtime || %{}, ["services", @service]) do
      %{"run" => run, "port" => port} = spec when is_binary(run) and is_integer(port) ->
        {:ok, Map.take(spec, ["run", "port", "ready", "env"])}

      _ ->
        {:error,
         "the #{build.environment} environment defines no #{@service} command service with a port"}
    end
  end

  # A throwaway sandbox of the build, with no egress, lists the extensions
  # and describes each.
  defp describe_build(org, build, spec) do
    name = sandbox_name("xd")
    target = {org.atespace, name}

    try do
      with :ok <- create_sandbox(org, name, build, []),
           {:ok, _} <- Runner.start_services(target, %{@service => spec}),
           {:ok, index} <- proxy_json(target, spec, :get, "/", nil),
           names when is_list(names) <- index["extensions"] || {:error, "no extensions listed"} do
        Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
          with {:ok, raw} <-
                 proxy_json(target, spec, :post, "/#{name}/describe", %{
                   "protocol" => Bree.Extensions.Manifest.protocol()
                 }),
               {:ok, manifest} <- Manifest.parse(raw),
               true <-
                 manifest["name"] == name ||
                   {:error, "#{name} describes itself as #{manifest["name"]}"} do
            {:cont, {:ok, [manifest | acc]}}
          else
            {:error, e} -> {:halt, {:error, "describing #{name}: #{message(e)}"}}
          end
        end)
        |> case do
          {:ok, manifests} -> {:ok, Enum.reverse(manifests)}
          error -> error
        end
      else
        {:error, e} -> {:error, "listing the extensions: #{message(e)}"}
      end
    after
      Substrate.delete_actor(org.atespace, name)
    end
  end

  defp digest(org, build, manifests) do
    with {:ok, entries} <- SourceDigest.entries(org.id, build.tree) do
      Enum.reduce_while(manifests, {:ok, []}, fn manifest, {:ok, acc} ->
        case SourceDigest.digest(entries, build.environment, manifest) do
          {:ok, digest} -> {:cont, {:ok, [{manifest, digest} | acc]}}
          {:error, e} -> {:halt, {:error, "naming #{manifest["name"]}'s version: #{e}"}}
        end
      end)
      |> case do
        {:ok, digested} -> {:ok, Enum.reverse(digested)}
        error -> error
      end
    end
  end

  defp message(%{message: m}), do: m
  defp message(m) when is_binary(m), do: m
  defp message(e), do: inspect(e)

  defp proxy_json(target, spec, method, path, body) do
    case Runner.proxy(
           target,
           method,
           spec["port"],
           path,
           body && Jason.encode!(body),
           @describe_timeout_ms
         ) do
      {:ok, %{status: 200, body: raw}} ->
        case Jason.decode(raw) do
          {:ok, %{} = map} -> {:ok, map}
          _ -> {:error, "#{path} answered with something other than a JSON object"}
        end

      {:ok, %{status: status, body: raw}} ->
        {:error, "#{path} answered #{status}: #{String.slice(raw || "", 0, 500)}"}

      {:error, e} ->
        {:error, e}
    end
  end

  defp create_sandbox(org, name, build, rules) do
    with {:ok, source} <- Builds.template(build),
         :ok <- created(fork(org.atespace, name, source)),
         {:ok, _} <- Substrate.put_egress_policy(org.atespace, name, rules),
         :ok <- reachable({org.atespace, name}, now_ms() + config(:start_wait_ms, 120_000)) do
      :ok
    else
      {:wait, why} -> {:error, why}
      {:error, %Bree.Agents.SetupError{message: m}} -> {:error, m}
      {:error, e} -> {:error, e}
    end
  end

  # A fork restores from its snapshot before its runner answers; a cold restore takes seconds.
  defp reachable(target, deadline) do
    case Runner.info(target) do
      {:ok, _} ->
        :ok

      {:error, %{status: status}} = error when status in [nil, 502, 503, 504] ->
        if now_ms() < deadline do
          Process.sleep(1_000)
          reachable(target, deadline)
        else
          error
        end

      error ->
        error
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp fork(atespace, name, {template, tag}),
    do: Substrate.fork_actor(atespace, name, template, tag)

  defp fork(atespace, name, template), do: Substrate.create_actor(atespace, name, template)

  defp created({:ok, _}), do: :ok
  defp created({:error, %Substrate.Error{code: :already_exists}}), do: :ok
  defp created({:error, e}), do: {:error, e}

  # Under the host's lock, so a newer head's deploy and this one don't interleave.
  defp record(org, build, digested) do
    Repo.transact(fn ->
      host =
        Repo.one(
          from h in Host,
            where:
              h.org_id == ^org.id and h.repository_id == ^build.repository_id and
                h.environment == ^build.environment,
            lock: "FOR UPDATE"
        )

      if host && host.head_contents == build.contents do
        {:ok, record_locked(org, host, build, digested)}
      else
        {:ok, []}
      end
    end)
    |> case do
      {:ok, pending} ->
        for {version, new} <- pending, do: Approvals.request(version, new)
        :ok

      error ->
        error
    end
  end

  defp record_locked(org, host, build, digested) do
    bree = Repo.get_by!(Principal, org_id: org.id, kind: "bree")
    repo = Repo.get!(Repository, host.repository_id)

    created =
      for {manifest, digest} <- digested,
          {version, new} <- [store_version(org, bree, host, build, manifest, digest)],
          version != nil do
        ensure_worker(version)
        {version, new}
      end

    names = Enum.map(digested, fn {m, _} -> m["name"] end)
    removed(org, bree, repo, names)
    returned(org, bree, repo, digested)

    Repo.update!(Ecto.Changeset.change(host, status: "deployed", deployed_build_id: build.id))

    Audit.record!(org.id, "extension.deployed",
      principal_id: bree.id,
      subject: host,
      data: %{
        build_id: build.id,
        commit: build.commit,
        merged_by_id: host.head_pushed_by_id,
        versions: for({v, _} <- created, do: v.digest),
        unchanged: length(digested) - length(created)
      }
    )

    Logger.info(
      "deployed #{length(created)} extension versions from #{repo.path}; #{length(digested) - length(created)} unchanged",
      org_id: org.id,
      build_id: build.id
    )

    for {%Version{} = v, new} <- created, needs_owner?(v, new), do: {v, new}
  end

  defp needs_owner?(%Version{merged_by_id: nil}, _new), do: true

  defp needs_owner?(version, new),
    do: new != [] or Repo.get!(Extension, version.extension_id).active_version_id == nil

  # nil for a manifest whose version exists: nothing of it changed.
  defp store_version(org, bree, host, build, manifest, digest) do
    extension = Extensions.ensure_extension(org.id, manifest["name"])
    active = Extensions.active_version(extension)

    case Repo.get_by(Version, extension_id: extension.id, digest: digest) do
      nil ->
        version =
          Repo.insert!(%Version{
            id: UUIDv7.generate(),
            org_id: org.id,
            extension_id: extension.id,
            digest: digest,
            origin: "build",
            build_id: build.id,
            manifest: manifest,
            permissions: manifest["permissions"],
            status: "pending",
            registered_by_id: bree.id,
            merged_by_id: host.head_pushed_by_id
          })

        Audit.record!(org.id, "extension.registered",
          principal_id: bree.id,
          subject: version,
          data: %{
            extension: extension.name,
            digest: digest,
            origin: "build",
            build_id: build.id
          }
        )

        {version, Manifest.new_approval(manifest, active && active.manifest)}

      # The head went back to a version that was live before: it's deployed again, by the same rules.
      %Version{status: "superseded"} = version ->
        version =
          Repo.update!(
            Ecto.Changeset.change(version,
              status: "pending",
              merged_by_id: host.head_pushed_by_id,
              approved_by_id: nil,
              approved_at: nil
            )
          )

        Audit.record!(org.id, "extension.registered",
          principal_id: bree.id,
          subject: version,
          data: %{extension: extension.name, digest: digest, origin: "build", again: true}
        )

        {version, Manifest.new_approval(version.manifest, active && active.manifest)}

      _ ->
        {nil, []}
    end
  end

  # An extension whose live version Bree built, and which the head no longer has, is paused.
  defp removed(org, bree, repo, names) do
    gone =
      Repo.all(
        from e in Extension,
          join: v in Version,
          on: v.id == e.active_version_id,
          where:
            e.org_id == ^org.id and v.origin == "build" and e.status == "active" and
              e.name not in ^names
      )

    for e <- gone do
      e =
        Repo.update!(
          Ecto.Changeset.change(e, status: "paused", paused_reason: "removed from #{repo.path}")
        )

      Audit.record!(org.id, "extension.paused",
        principal_id: bree.id,
        subject: e,
        data: %{reason: e.paused_reason}
      )
    end
  end

  # An extension the head had dropped, back with its live version's code, is resumed.
  defp returned(org, bree, repo, digested) do
    reason = "removed from #{repo.path}"

    for {manifest, digest} <- digested,
        %Extension{status: "paused", paused_reason: ^reason} = e <-
          [Repo.get_by(Extension, org_id: org.id, name: manifest["name"])],
        %Version{digest: ^digest} <- [Extensions.active_version(e)] do
      e = Repo.update!(Ecto.Changeset.change(e, status: "active", paused_reason: nil))

      Audit.record!(org.id, "extension.resumed",
        principal_id: bree.id,
        subject: e,
        data: %{reason: "back in #{repo.path}"}
      )

      Extensions.Deliveries.wake_extension(e)
    end
  end

  ## Workers

  @doc """
  Starts a version's worker: a sandbox forked from its build, reaching only
  the core, serving that extension alone. Once it describes itself as the
  version did, it's ready, and a version that needs nothing new and that a
  member merged goes live.
  """
  def start_worker(org_id, worker_id) do
    with %HostedWorker{status: "starting"} = worker <- Repo.get(HostedWorker, worker_id) do
      org = Repo.get!(Organization, org_id)
      version = Repo.get!(Version, worker.version_id)
      build = version.build_id && Repo.get(Build, version.build_id)
      target = {org.atespace, worker.sandbox_name}
      name = version.manifest["name"]

      result =
        with %Build{} <- build || {:error, "its build is gone"},
             {:ok, spec} <- worker_service(build),
             spec = put_in(spec, [Access.key("env", %{}), "BREE_EXTENSION"], name),
             :ok <- create_sandbox(org, worker.sandbox_name, build, [Provisioner.core_rule()]),
             {:ok, _} <- Runner.start_services(target, %{@service => spec}),
             {:ok, raw} <-
               proxy_json(target, spec, :post, "/#{name}/describe", %{
                 "protocol" => Bree.Extensions.Manifest.protocol()
               }),
             {:ok, manifest} <- Manifest.parse(raw),
             true <-
               Extensions.canonical(manifest) == Extensions.canonical(version.manifest) ||
                 {:error, "it describes itself differently from when it was deployed"} do
          :ok
        end

      case result do
        :ok ->
          Repo.update!(
            Ecto.Changeset.change(worker, status: "ready", error: nil, last_active_at: now())
          )

          Logger.info("extension worker #{worker.sandbox_name} is ready",
            org_id: org_id,
            extension: name,
            version: version.digest
          )

          go_live(version)
          freeze(Repo.reload!(worker), version, org.atespace)
          :ok

        {:error, e} ->
          message = message(e)

          Repo.update!(Ecto.Changeset.change(worker, status: "failed", error: message))
          discard(org.atespace, worker.sandbox_name)

          Audit.record!(org_id, "extension.worker_failed",
            subject: version,
            outcome: "error",
            data: %{sandbox: worker.sandbox_name, error: message}
          )

          Logger.error("extension worker #{worker.sandbox_name} failed: #{message}",
            org_id: org_id,
            extension: name
          )

          {:error, message}
      end
    else
      _ -> :ok
    end
  end

  defp go_live(%Version{status: "pending", approved_by_id: owner} = v) when is_binary(owner) do
    case Extensions.activate_approved(v) do
      {:ok, _} -> :ok
      {:error, _} -> :ok
    end
  end

  defp go_live(%Version{status: "pending", merged_by_id: merged_by} = v)
       when is_binary(merged_by) do
    case Extensions.deploy_merged(v) do
      {:ok, _} -> :ok
      {:error, _} -> :ok
    end
  end

  defp go_live(_version), do: :ok

  @doc """
  Gives a version Bree built a worker that is ready or starting. One that
  failed, was retired or deleted is started again in a new sandbox, from the
  version's build. `:ready`, or `:starting`: the version goes live once its
  worker is ready. A version registered by URL is always `:ready`.
  """
  def ensure_worker(%Version{origin: "build"} = version) do
    case Repo.get_by(HostedWorker, version_id: version.id) do
      %HostedWorker{status: "ready"} ->
        :ready

      %HostedWorker{status: "starting"} ->
        :starting

      %HostedWorker{} = worker ->
        org = Repo.get!(Organization, version.org_id)
        reason = "started again for #{short(version.digest)}, whose worker was #{worker.status}"
        replace(worker, version, org, reason, worker.status, "ok")
        :starting

      nil ->
        worker =
          Repo.insert!(%HostedWorker{
            id: UUIDv7.generate(),
            org_id: version.org_id,
            version_id: version.id,
            sandbox_name: sandbox_name("xw"),
            status: "starting"
          })

        Jobs.enqueue(Jobs.ExtensionWorkerStart.for(worker))
        :starting
    end
  end

  def ensure_worker(%Version{}), do: :ready

  @doc """
  Sends `body` to `path` (`/handle` or `/tool`) of the version's worker.
  `{:ok, %{status, body}}` is the worker's answer.
  """
  def call(%Version{origin: "build"} = version, path, body, timeout_ms) do
    case Repo.get_by(HostedWorker, version_id: version.id) do
      %HostedWorker{status: "ready"} = worker ->
        org = Repo.get!(Organization, version.org_id)

        case begin_call(worker) do
          {:ok, worker} ->
            send_call(worker, version, org, path, body, timeout_ms)

          :changed ->
            call(version, path, body, timeout_ms)

          {:error, _} = error ->
            error
        end

      %HostedWorker{status: "failed"} = worker when version.status == "active" ->
        if DateTime.diff(now(), worker.updated_at, :second) >= 60 do
          org = Repo.get!(Organization, version.org_id)
          replace(worker, version, org, "restarted after: #{worker.error}", "failed")
        end

        {:error,
         %{message: "the extension's worker failed and is being restarted: #{worker.error}"}}

      %HostedWorker{status: status, error: error} ->
        {:error,
         %{
           message: "the extension's worker is #{status}" <> if(error, do: ": #{error}", else: "")
         }}

      nil ->
        {:error, %{message: "the extension's version has no worker"}}
    end
  end

  defp send_call(worker, version, org, path, body, timeout_ms) do
    started = System.monotonic_time(:millisecond)

    try do
      case Runner.proxy(
             {org.atespace, worker.sandbox_name},
             :post,
             port(version),
             "/#{version.manifest["name"]}#{path}",
             body,
             timeout_ms
           ) do
        {:error, _} = error ->
          replace_if_lost(worker, version, org)
          error

        answer ->
          if worker.suspended_at do
            ms = System.monotonic_time(:millisecond) - started

            Logger.info(
              "extension worker #{worker.sandbox_name} resumed for #{path}, answered in #{ms} ms",
              org_id: org.id,
              extension: version.manifest["name"],
              version: version.digest,
              duration_ms: ms
            )
          end

          answer
      end
    after
      end_call(worker, version, org)
    end
  end

  # Counts the call in flight, unless a suspend is under way: then it waits
  # for the suspend to finish, and the request resumes the sandbox. The
  # worker returned keeps the `suspended_at` it had before the call.
  defp begin_call(worker, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @suspend_wait_ms

    {_, rows} =
      Repo.update_all(
        from(w in HostedWorker,
          where:
            w.id == ^worker.id and w.status == "ready" and
              w.sandbox_name == ^worker.sandbox_name and is_nil(w.suspending_at),
          select: w
        ),
        inc: [in_flight: 1],
        set: [last_active_at: now(), suspended_at: nil, updated_at: now()]
      )

    case rows do
      [counted] ->
        {:ok, %{counted | suspended_at: worker.suspended_at}}

      [] ->
        case Repo.get(HostedWorker, worker.id) do
          %HostedWorker{status: "ready", suspending_at: %DateTime{} = at} = current ->
            if System.monotonic_time(:millisecond) < deadline do
              Process.sleep(@suspend_poll_ms)
              begin_call(current, deadline)
            else
              {:error,
               %{
                 message:
                   "the extension's worker has been suspending since #{DateTime.to_iso8601(at)}"
               }}
            end

          _ ->
            :changed
        end
    end
  end

  defp end_call(worker, version, org) do
    {_, rows} =
      Repo.update_all(
        from(w in HostedWorker, where: w.id == ^worker.id and w.in_flight > 0, select: w),
        inc: [in_flight: -1]
      )

    case rows do
      [%HostedWorker{in_flight: 0} = idle] -> freeze_later(idle, version, org)
      _ -> :ok
    end
  end

  defp freeze_later(worker, version, org) do
    if config(:freeze, :async) == :async do
      Task.Supervisor.start_child(Bree.Background, fn ->
        Repo.with_org(org.id, fn -> freeze(worker, version, org.atespace) end)
      end)
    else
      freeze(worker, version, org.atespace)
    end

    :ok
  end

  @doc """
  Suspends a worker that has nothing in flight and isn't suspended. Calls
  that start meanwhile wait for the suspend to finish (`begin_call/2`).
  """
  def freeze(%HostedWorker{} = worker, %Version{} = version, atespace) do
    {n, _} =
      Repo.update_all(
        from(w in HostedWorker,
          where:
            w.id == ^worker.id and w.sandbox_name == ^worker.sandbox_name and
              w.status in ["ready", "retired"] and w.in_flight == 0 and
              is_nil(w.suspending_at) and is_nil(w.suspended_at)
        ),
        set: [suspending_at: now()]
      )

    if n == 1, do: suspend(worker, version, atespace), else: :ok
  end

  defp suspend(worker, version, atespace) do
    started = System.monotonic_time(:millisecond)
    result = Substrate.suspend_actor(atespace, worker.sandbox_name, :async)
    ms = System.monotonic_time(:millisecond) - started
    meta = [org_id: worker.org_id, extension: version.manifest["name"], version: version.digest]

    suspended =
      case result do
        {:ok, _} -> true
        {:error, %Substrate.Error{code: :not_found}} -> true
        {:error, _} -> false
      end

    Repo.update_all(
      from(w in HostedWorker,
        where: w.id == ^worker.id and w.sandbox_name == ^worker.sandbox_name
      ),
      set:
        [suspending_at: nil, updated_at: now()] ++
          if(suspended, do: [suspended_at: now()], else: [])
    )

    case result do
      {:error, %Substrate.Error{code: :not_found} = _} ->
        :ok

      {:error, e} ->
        Logger.warning("suspending #{worker.sandbox_name} failed: #{message(e)}", meta)

      {:ok, _} ->
        Logger.info(
          "extension worker #{worker.sandbox_name} suspended in #{ms} ms",
          meta ++ [duration_ms: ms]
        )
    end

    :ok
  end

  # A worker's sandbox holds nothing of its own: one that crashed or is gone
  # is replaced by a fresh one from the same build, under a new name.
  defp replace_if_lost(worker, version, org) do
    case Substrate.get_actor(org.atespace, worker.sandbox_name) do
      {:ok, %{state: :crashed} = a} ->
        replace(
          worker,
          version,
          org,
          "its sandbox crashed: #{a.crash_message || "no reason given"}",
          "ready"
        )

      {:error, %Substrate.Error{code: :not_found}} ->
        replace(worker, version, org, "its sandbox is gone", "ready")

      _ ->
        :ok
    end
  end

  defp replace(worker, version, org, reason, from, outcome \\ "error") do
    {n, _} =
      Repo.update_all(
        from(w in HostedWorker,
          where:
            w.id == ^worker.id and w.sandbox_name == ^worker.sandbox_name and w.status == ^from
        ),
        set: [
          sandbox_name: sandbox_name("xw"),
          status: "starting",
          error: reason,
          suspended_at: nil,
          updated_at: now()
        ]
      )

    if n == 1 do
      fresh = Repo.get!(HostedWorker, worker.id)
      Jobs.enqueue(Jobs.ExtensionWorkerStart.for(fresh))

      Audit.record!(org.id, "extension.worker_replaced",
        subject: version,
        outcome: outcome,
        data: %{sandbox: worker.sandbox_name, replacement: fresh.sandbox_name, reason: reason}
      )

      Logger.log(
        if(outcome == "ok", do: :info, else: :warning),
        "extension worker #{worker.sandbox_name} replaced by #{fresh.sandbox_name}: #{reason}",
        org_id: org.id,
        extension: version.manifest["name"],
        version: version.digest
      )

      discard(org.atespace, worker.sandbox_name)
    end

    :ok
  end

  # A worker's sandbox that won't serve again holds nothing worth keeping.
  defp discard(atespace, name) do
    case Substrate.delete_actor(atespace, name) do
      {:ok, _} -> :ok
      {:error, %Substrate.Error{code: :not_found}} -> :ok
      {:error, e} -> Logger.warning("deleting #{name} failed: #{message(e)}")
    end
  end

  defp port(%Version{build_id: id}) do
    with %Build{} = build <- Repo.get(Build, id),
         {:ok, spec} <- worker_service(build) do
      spec["port"]
    else
      _ -> 8080
    end
  end

  @doc """
  Whether `identity`, an actor JWT's, is the worker a call's lease went to:
  the worker of `version_id`, the delivery's version, or for a tool call
  (nil) one of the extension's. A retired worker finishes what it was sent.
  """
  def worker_of?(%Extension{} = ext, version_id, %Organization{atespace: atespace}, %{
        atespace: atespace,
        sandbox: sandbox
      }) do
    query =
      from w in HostedWorker,
        join: v in Version,
        on: v.id == w.version_id,
        where:
          v.extension_id == ^ext.id and w.sandbox_name == ^sandbox and
            w.status in ["ready", "retired"]

    query = if version_id, do: where(query, [w], w.version_id == ^version_id), else: query
    Repo.exists?(query)
  end

  def worker_of?(_ext, _version_id, _org, _identity), do: false

  @doc "The core's action API as workers reach it."
  def api_url, do: Provisioner.core_url() <> "/ext/v1"

  ## Sweep

  @doc """
  Suspends workers that have nothing in flight and aren't suspended (one
  normally is as soon as its last call ends), retires workers of versions no
  longer pending or live, and deletes the sandboxes of workers retired more
  than `grace_ms` ago. It also clears what a core node that stopped
  mid-call or mid-suspend left behind.
  """
  def sweep(grace_ms \\ config(:retire_grace_ms, 900_000)) do
    rows =
      Repo.system(fn ->
        Repo.all(
          from w in HostedWorker,
            join: v in Version,
            on: v.id == w.version_id,
            where: w.status in ["ready", "failed", "retired"],
            select: {w, v}
        )
      end)

    for {worker, version} <- rows do
      Repo.with_org(worker.org_id, fn -> sweep_one(worker, version, grace_ms) end)
    end

    :ok
  end

  defp sweep_one(worker, version, grace_ms) do
    atespace = Repo.get!(Organization, worker.org_id).atespace
    live? = version.status in ["active", "pending"]
    worker = clear_stale(worker, version)

    cond do
      worker.status == "retired" and
          DateTime.diff(now(), worker.retired_at, :millisecond) > grace_ms ->
        case Substrate.delete_actor(atespace, worker.sandbox_name) do
          {:ok, _} -> set(worker, status: "deleted")
          {:error, %Substrate.Error{code: :not_found}} -> set(worker, status: "deleted")
          {:error, e} -> Logger.warning("deleting #{worker.sandbox_name} failed: #{message(e)}")
        end

      worker.status in ["ready", "failed"] and not live? ->
        retired = set(worker, status: "retired", retired_at: now())
        if retired.status == "retired", do: freeze(retired, version, atespace)

      worker.status in ["ready", "retired"] ->
        freeze(worker, version, atespace)

      true ->
        :ok
    end
  end

  # A suspend or a call whose core node stopped before it finished.
  defp clear_stale(worker, version) do
    meta = [org_id: worker.org_id, extension: version.manifest["name"], version: version.digest]

    cond do
      worker.suspending_at &&
          DateTime.diff(now(), worker.suspending_at, :second) > @stale_suspending_s ->
        Logger.warning("clearing #{worker.sandbox_name}'s unfinished suspend", meta)
        set(worker, suspending_at: nil)

      worker.in_flight > 0 && worker.last_active_at &&
          DateTime.diff(now(), worker.last_active_at, :second) > @stale_in_flight_s ->
        Logger.warning(
          "clearing #{worker.in_flight} call(s) #{worker.sandbox_name} never finished",
          meta
        )

        set(worker, in_flight: 0)

      true ->
        worker
    end
  end

  # Only if the worker is still as the sweep read it: a restart may have given it a new sandbox since.
  defp set(worker, changes) do
    {n, _} =
      Repo.update_all(
        from(w in HostedWorker,
          where:
            w.id == ^worker.id and w.sandbox_name == ^worker.sandbox_name and
              w.status == ^worker.status
        ),
        set: Keyword.put(changes, :updated_at, now())
      )

    if n == 1, do: struct(worker, changes), else: worker
  end

  ## Helpers

  defp sandbox_name(prefix) do
    prefix <> "-" <> (:crypto.strong_rand_bytes(8) |> Base.encode32(case: :lower, padding: false))
  end

  defp short(digest), do: digest |> String.split(":") |> List.last() |> String.slice(0, 12)
  defp now, do: Bree.Clock.now()
  defp config(key, default), do: Application.get_env(:bree, __MODULE__, [])[key] || default
end
