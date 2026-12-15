defmodule Bree.Builds do
  @moduledoc """
  Environment builds (ADR 0016, ADR 0019). A build is one environment a
  repository's `.bree/` defines, at one commit. `Bree.Builds.Run` builds its
  image with bree-builder, turns it into a template, runs the warm stage on
  Substrate and tags the result. Tasks start from a build of their commit;
  a build of the same digest, which names what it's built from, is reused
  (ADR 0022).

  Each build's events are broadcast on `Bree.PubSub` as
  `{:build_event, build_id, event}`; the last is `ready` or `failed`.
  """
  import Ecto.Query
  require Logger
  alias Bree.{Audit, Jobs, Repo, Scope}
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Builds.{Approval, Build, Run}
  alias Bree.Git.Repository
  alias Bree.Jobs.{BuildReport, FollowBranch}

  @doc """
  Builds an environment of a repository at `ref` (its default branch when
  nil), for an owner. `environment` may be nil when the commit defines only
  one. With `follow: true` the caller is subscribed to its events first.
  """
  def start(scope, path, ref, environment, opts \\ [])

  def start(
        %Scope{org: org, principal: %{role: "owner"} = principal},
        path,
        ref,
        environment,
        opts
      ) do
    with {:ok, repo} <- Bree.Git.get_repository(org.id, path),
         :ok <- Bree.Git.check_active(repo),
         {:ok, fetched} <- Bree.Git.fetch(repo, ref),
         {:ok, name} <- pick_environment(fetched.environments, environment),
         true <- name != nil || {:error, :no_environments} do
      {:ok, create(org, principal, repo, name, fetched, opts)}
    end
  end

  def start(_scope, _path, _ref, _environment, _opts), do: {:error, :not_an_owner}

  @doc "How the organization's builds run (ADR 0023), its defaults when unset."
  def settings(org_id) do
    Repo.with_org(org_id, fn -> Repo.get(Bree.Builds.Settings, org_id) end) ||
      %Bree.Builds.Settings{org_id: org_id}
  end

  @doc "Changes how the organization's builds run, for an owner."
  def put_settings(%Scope{org: org, principal: %{role: "owner"} = principal}, attrs) do
    Repo.with_org(org.id, fn ->
      changeset = Bree.Builds.Settings.changeset(settings(org.id), attrs)

      save =
        if Ecto.get_meta(changeset.data, :state) == :loaded,
          do: &Repo.update/1,
          else: &Repo.insert/1

      with {:ok, saved} <- save.(changeset) do
        Audit.record!(org.id, "build.settings_changed",
          principal_id: principal.id,
          data: Map.take(saved, [:executor_idle_minutes])
        )

        {:ok, saved}
      end
    end)
  end

  def put_settings(_scope, _attrs), do: {:error, :not_an_owner}

  @doc "The organization's tool caches (ADR 0023)."
  def tool_caches(%Scope{org: org}), do: Bree.Builder.tool_caches(org.id)

  @doc "Empties a tool cache, for an owner, so builds start it afresh."
  def evict_tool_cache(%Scope{org: org, principal: %{role: "owner"} = principal}, name)
      when is_binary(name) do
    with :ok <- Bree.Builder.evict_tool_cache(org.id, name) do
      Repo.with_org(org.id, fn ->
        Audit.record!(org.id, "tool_cache.evicted",
          principal_id: principal.id,
          data: %{name: name}
        )
      end)

      :ok
    end
  end

  def evict_tool_cache(_scope, _name), do: {:error, :not_an_owner}

  # What forces a build to rerun steps, kept with it.
  defp options(opts) do
    %{}
    |> then(&if(opts[:no_cache], do: Map.put(&1, "no_cache", true), else: &1))
    |> then(&if(opts[:rerun] not in [nil, []], do: Map.put(&1, "rerun", opts[:rerun]), else: &1))
    |> then(&if(opts[:secrets], do: Map.put(&1, "secrets", opts[:secrets]), else: &1))
  end

  @doc """
  The build a task's workspace starts from: the newest ready build of the
  same environment and digest, else one still building, else a new one
  (ADR 0022, ADR 0026). The task's checkout brings an older snapshot's files
  up to its commit.
  """
  def for_task(
        %Organization{} = org,
        %Principal{} = principal,
        %Repository{} = repo,
        name,
        fetched
      ) do
    digest = digest_of(fetched, name)

    latest(org.id, repo.id, name, digest, ["ready"]) ||
      latest(org.id, repo.id, name, digest, ["building", "warming"]) ||
      create(org, principal, repo, name, fetched, [])
  end

  @doc """
  Builds an environment from a task's workspace: its files as stored by the
  builder (`stored`, with `tree` and `digests`) and the workspace's HEAD
  (ADR 0022). A ready build of the same digest is reused at once, as a build
  of its own for the task.
  """
  def from_workspace(
        %Organization{} = org,
        %Principal{} = principal,
        task,
        repo,
        name,
        stored,
        head,
        opts \\ []
      ) do
    source = %{
      tree: stored.tree,
      ref: nil,
      commit: head,
      digests: stored.digests,
      contents: stored[:contents] || %{}
    }

    digest = digest_of(source, name)
    ready = if opts[:no_cache], do: nil, else: latest(org.id, repo.id, name, digest, ["ready"])

    case ready do
      %Build{} = ready ->
        build =
          Repo.with_org(org.id, fn ->
            Repo.insert!(%Build{
              org_id: org.id,
              repository_id: repo.id,
              environment: name,
              principal_id: principal.id,
              task_id: task.id,
              tree: stored.tree,
              commit: head,
              digest: digest,
              contents: contents_of(source, name),
              status: "ready",
              steps: ready.steps,
              image: ready.image,
              runtime: ready.runtime,
              key: ready.key,
              template: ready.template,
              warm_tag: ready.warm_tag,
              finished_at: now()
            })
          end)

        Audit.record!(org.id, "build.reused",
          principal_id: principal.id,
          subject: build,
          data: %{task_id: task.id, environment: name, digest: digest, from: ready.id}
        )

        {:reused, build}

      nil ->
        {:started, create(org, principal, repo, name, source, Keyword.put(opts, :task, task))}
    end
  end

  @doc """
  After a push to a branch, builds each environment it defines whose digest
  has no build yet, as Bree, so tasks on it don't wait (ADR 0022). On the
  default branch it also keeps each environment's snapshot current: a commit
  whose contents no build holds is built too, one at a time, and the branch
  is checked again when that build ends (ADR 0026).
  """
  def on_push(%Repository{} = repo, branch, opts \\ []) do
    with {:ok, fetched} <- Bree.Git.fetch(repo, branch) do
      {:ok, build_pushed(repo, branch, fetched, opts)}
    end
  end

  @doc """
  After the organization's secrets changed: builds of its repositories'
  default branches that failed are tried again, since one may have failed for
  want of a secret.
  """
  def retry_failed(org_id) do
    repos =
      Repo.with_org(org_id, fn ->
        Repo.all(
          from r in Repository,
            where:
              r.org_id == ^org_id and
                r.id in subquery(
                  from b in Build,
                    where: b.org_id == ^org_id and b.status == "failed" and is_nil(b.task_id),
                    select: b.repository_id
                )
        )
      end)

    for repo <- repos do
      case Repo.with_org(org_id, fn -> on_push(repo, repo.default_branch, retry_failed: true) end) do
        {:ok, []} ->
          :ok

        {:ok, ids} ->
          Logger.info("secrets changed: building #{length(ids)} environments again",
            org_id: org_id,
            repository: repo.path
          )

        {:error, e} ->
          Logger.warning("secrets changed: fetching #{repo.path} failed: #{inspect(e)}",
            org_id: org_id
          )
      end
    end

    :ok
  end

  @doc """
  A build of the default branch ended after another push arrived: if the
  branch has moved on to contents no build holds, the next refresh starts
  (ADR 0026).
  """
  def follow_branch(%Build{behind: true, task_id: nil, ref: "refs/heads/" <> branch} = build) do
    repo = Repo.with_org(build.org_id, fn -> Repo.get!(Repository, build.repository_id) end)

    with true <- branch == repo.default_branch,
         {:ok, fetched} <- Bree.Git.fetch(repo, branch),
         true <- fetched.commit != build.commit do
      ids = build_pushed(repo, branch, fetched, [])
      if ids != [], do: Logger.info("following #{branch}: building #{length(ids)} environments")
      :ok
    else
      false -> :ok
      {:error, e} -> {:error, "following #{branch} of #{repo.path} failed: #{inspect(e)}"}
    end
  end

  def follow_branch(_build), do: :ok

  defp build_pushed(repo, branch, fetched, opts) do
    org = Repo.get!(Organization, repo.org_id)
    bree = Repo.get_by!(Principal, org_id: org.id, kind: "bree")
    default? = branch == repo.default_branch

    for name <- fetched.environments,
        not failed_already?(org.id, repo.id, name, fetched, opts),
        build?(org, repo, name, fetched, default?) do
      create(org, bree, repo, name, fetched, []).id
    end
  end

  @live ["ready", "building", "warming"]

  defp build?(org, repo, name, fetched, default?) do
    cond do
      latest(org.id, repo.id, name, digest_of(fetched, name), @live) == nil -> true
      not default? -> false
      holding(org.id, repo.id, name, contents_of(fetched, name)) -> false
      mark_behind(org.id, repo.id, name, fetched.ref) > 0 -> false
      true -> true
    end
  end

  # A push leaves a definition that failed alone: building it again fails the same way.
  defp failed_already?(org_id, repo_id, name, fetched, opts) do
    case !opts[:retry_failed] &&
           latest(org_id, repo_id, name, digest_of(fetched, name), ["failed" | @live]) do
      %Build{status: "failed", contents: c} -> c == contents_of(fetched, name)
      _ -> false
    end
  end

  defp contents_of(source, name), do: get_in(source, [:contents, name])

  defp holding(_org_id, _repo_id, _name, nil), do: true

  defp holding(org_id, repo_id, name, contents) do
    Repo.with_org(org_id, fn ->
      Repo.exists?(
        from b in Build,
          where:
            b.org_id == ^org_id and b.repository_id == ^repo_id and b.environment == ^name and
              b.contents == ^contents and b.status in @live
      )
    end)
  end

  # Refreshes run one at a time: the one running learns the branch moved on.
  defp mark_behind(org_id, repo_id, name, ref) do
    Repo.with_org(org_id, fn ->
      {n, _} =
        Repo.update_all(
          from(b in Build,
            where:
              b.org_id == ^org_id and b.repository_id == ^repo_id and b.environment == ^name and
                b.ref == ^ref and is_nil(b.task_id) and b.status in ["building", "warming"]
          ),
          set: [behind: true]
        )

      n
    end)
  end

  defp digest_of(source, name), do: get_in(source, [:digests, name])

  defp latest(_org_id, _repo_id, _name, nil, _statuses), do: nil

  defp latest(org_id, repo_id, name, digest, statuses) do
    Repo.with_org(org_id, fn ->
      Repo.one(
        from b in Build,
          where:
            b.org_id == ^org_id and b.repository_id == ^repo_id and b.environment == ^name and
              b.digest == ^digest and b.status in ^statuses,
          order_by: [desc: b.inserted_at],
          limit: 1
      )
    end)
  end

  @doc """
  Which environment of those a commit defines: the one named, the only one, or
  nil when it defines none (the generic environment).
  """
  @spec pick_environment([String.t()], String.t() | nil) ::
          {:ok, String.t() | nil} | {:error, String.t()}
  def pick_environment([], nil), do: {:ok, nil}

  def pick_environment([], name),
    do: {:error, "the repository defines no environments, so there's no #{name}"}

  def pick_environment([one], nil), do: {:ok, one}

  def pick_environment(names, nil),
    do:
      {:error,
       "the repository defines several environments (#{Enum.join(names, ", ")}); name one"}

  def pick_environment(names, name) do
    if name in names,
      do: {:ok, name},
      else:
        {:error,
         "the repository defines no environment #{name}; it defines: #{Enum.join(names, ", ")}"}
  end

  defp create(org, principal, repo, name, fetched, opts) do
    build =
      Repo.with_org(org.id, fn ->
        build =
          Repo.insert!(%Build{
            org_id: org.id,
            repository_id: repo.id,
            environment: name,
            principal_id: principal.id,
            task_id: opts[:task] && opts[:task].id,
            tree: fetched.tree,
            ref: fetched.ref,
            commit: fetched.commit,
            digest: digest_of(fetched, name),
            contents: contents_of(fetched, name),
            options: options(opts),
            status: "building"
          })

        Audit.record!(org.id, "build.started",
          principal_id: principal.id,
          subject: build,
          data: %{
            repository: repo.path,
            environment: name,
            ref: fetched.ref,
            commit: fetched.commit,
            tree: fetched.tree,
            digest: digest_of(fetched, name),
            task_id: opts[:task] && opts[:task].id,
            options: build.options
          }
        )

        forced = Map.take(build.options, ["no_cache", "rerun"])

        if forced != %{} do
          Audit.record!(org.id, "build.forced",
            principal_id: principal.id,
            subject: build,
            data: forced
          )
        end

        build
      end)

    if opts[:follow], do: subscribe(build.id)
    {:ok, _} = Run.start(org, build)
    build
  end

  @doc "The template a workspace of the build starts from, or why it can't start yet."
  def template(%Build{status: "ready", template: t, warm_tag: nil}), do: {:ok, t}
  def template(%Build{status: "ready", template: t, warm_tag: tag}), do: {:ok, {t, tag}}

  def template(%Build{status: "failed", environment: name, error: error}),
    do: {:error, "the #{name} environment failed to build: #{error}"}

  def template(%Build{environment: name}), do: {:wait, "the #{name} environment is building"}

  def subscribe(build_id), do: Phoenix.PubSub.subscribe(Bree.PubSub, topic(build_id))
  def unsubscribe(build_id), do: Phoenix.PubSub.unsubscribe(Bree.PubSub, topic(build_id))

  @doc false
  def broadcast(build_id, event),
    do: Phoenix.PubSub.broadcast(Bree.PubSub, topic(build_id), {:build_event, build_id, event})

  defp topic(id), do: "build:" <> id

  def get(org_id, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.with_org(org_id, fn -> Repo.get_by(Build, org_id: org_id, id: id) end)
      :error -> nil
    end
  end

  @doc "The builds a task asked for, newest first."
  def for_task_list(org_id, task_id, limit \\ 10) do
    Repo.with_org(org_id, fn ->
      Repo.all(
        from b in Build,
          where: b.org_id == ^org_id and b.task_id == ^task_id,
          order_by: [desc: b.inserted_at],
          limit: ^limit
      )
    end)
  end

  @doc "A repository's latest builds, newest first."
  def list(org_id, %Repository{id: repo_id}, limit \\ 20) do
    Repo.with_org(org_id, fn ->
      Repo.all(
        from b in Build,
          where: b.org_id == ^org_id and b.repository_id == ^repo_id,
          order_by: [desc: b.inserted_at],
          limit: ^limit
      )
    end)
  end

  @doc "A ready build in the organization with the same key, whose template and tag can be reused."
  def ready_with_key(org_id, key) do
    Repo.with_org(org_id, fn ->
      Repo.one(
        from b in Build,
          where: b.org_id == ^org_id and b.key == ^key and b.status == "ready",
          order_by: [desc: b.finished_at],
          limit: 1
      )
    end)
  end

  @running ["building", "warming"]

  @doc false
  # Changes a build that's still running. `:stopped` when it has ended since,
  # as a cancelled one has: whoever was running it stops there.
  def advance(%Build{id: id, org_id: org_id}, changes) do
    Repo.with_org(org_id, fn ->
      query = from b in Build, where: b.id == ^id and b.status in @running, select: b

      case Repo.update_all(query, set: Keyword.put(changes, :updated_at, now())) do
        {1, [build]} -> {:ok, build}
        {0, _} -> :stopped
      end
    end)
  end

  @doc false
  # Forgets the build's warm sandbox, if it's still `sandbox`. The caller deletes
  # the sandbox only after this: a run that has lost its build can't write, so
  # it never deletes a sandbox its successor took on.
  def forget_warm_sandbox(%Build{id: id, org_id: org_id}, sandbox) do
    Repo.with_org(org_id, fn ->
      Repo.update_all(from(b in Build, where: b.id == ^id and b.warm_sandbox == ^sandbox),
        set: [warm_sandbox: nil]
      )
    end)

    :ok
  end

  @doc false
  def put_step(%Build{id: id, org_id: org_id}, step, result) do
    Repo.with_org(org_id, fn ->
      Repo.update_all(
        from(b in Build,
          where: b.id == ^id and b.status in @running,
          update: [set: [steps: fragment("? || ?", b.steps, type(^%{step => result}, :map))]]
        ),
        []
      )
    end)

    :ok
  end

  @doc false
  def mark_ready(%Build{} = build, changes) do
    changes = Keyword.merge(changes, status: "ready", error: nil, finished_at: now())

    finish(build, changes, fn build ->
      Audit.record!(build.org_id, "build.ready",
        principal_id: build.principal_id,
        subject: build,
        data: %{template: build.template, warm_tag: build.warm_tag, image: build.image}
      )
    end)
  end

  @doc false
  def mark_failed(%Build{} = build, error) do
    finish(build, [status: "failed", error: error, finished_at: now()], fn build ->
      Audit.record!(build.org_id, "build.failed",
        principal_id: build.principal_id,
        subject: build,
        outcome: "error",
        data: %{error: error}
      )
    end)
  end

  # A build's end, its audit event and what's owed because of it commit together.
  defp finish(%Build{org_id: org_id} = build, changes, audit) do
    Repo.with_org(org_id, fn ->
      {:ok, result} =
        Repo.transact(fn ->
          with {:ok, build} <- advance(build, changes) do
            audit.(build)
            if report?(build), do: Jobs.enqueue(BuildReport.for(build))
            if follow?(build), do: Jobs.enqueue(FollowBranch.for(build))
            Bree.Extensions.Hosting.build_finished(build)
            waiting_tasks(build)
            {:ok, {:ok, build}}
          else
            :stopped -> {:ok, :stopped}
          end
        end)

      result
    end)
  end

  # Tasks whose workspace starts from the build stop waiting for it.
  defp waiting_tasks(%Build{id: id, org_id: org_id}) do
    for task_id <-
          Repo.all(
            from t in Bree.Tasks.Task,
              where: t.org_id == ^org_id and t.build_id == ^id and t.status == "working",
              select: t.id
          ),
        do: Bree.Surfaces.task_waiting_changed(task_id)
  end

  # A task's agent hears how a build it asked for ended; not one an owner approved.
  defp report?(%Build{task_id: task_id, options: options}),
    do: is_binary(task_id) and not is_map_key(options, "secrets")

  defp follow?(%Build{behind: true, task_id: nil, ref: "refs/heads/" <> _}), do: true
  defp follow?(_build), do: false

  @doc """
  Starts a run for each build that's building or warming and that no live
  instance owns (ADR 0028), as after a node stops or fails. A build still
  running in the builder is reattached to; one the builder lost runs again,
  its finished steps cached; one warming carries its warm stage on where its
  sandbox's runner allows, and starts it again otherwise. Builds younger than
  `older_than_s` are left alone: their run may be starting.
  """
  def sweep(older_than_s \\ 30) do
    cutoff = DateTime.add(now(), -older_than_s)

    builds =
      Repo.system(fn ->
        Repo.all(from b in Build, where: b.status in @running and b.inserted_at <= ^cutoff)
      end)

    elsewhere = Bree.Claims.owned_elsewhere("build")

    for build <- builds,
        build.id not in elsewhere,
        Registry.lookup(Bree.Builds.Runs, build.id) == [] do
      org = Repo.system(fn -> Repo.get!(Organization, build.org_id) end)

      Logger.info("resuming build #{build.id} (#{build.status})",
        build_id: build.id,
        org_id: org.id
      )

      {:ok, _} = Run.start(org, build, resume: true)
    end

    :ok
  end

  @doc """
  Approves `names` for the environment a finished build built (ADR 0025):
  every later build of that environment in its repository receives them,
  whoever starts it. Then builds it again, with the same task, tree and
  commit. For an owner, who can manage the secrets.
  """
  def approve(%Scope{org: org, principal: %{role: "owner"} = principal}, id, names)
      when is_list(names) and names != [] do
    with %Build{} = build <- get(org.id, id) || {:error, :not_found},
         true <- build.status in ["ready", "failed"] || {:error, :not_finished},
         {:ok, secrets} <- known_secrets(org.id, names),
         %Repository{} = repo <-
           Repo.with_org(org.id, fn -> Repo.get(Repository, build.repository_id) end) ||
             {:error, :not_found} do
      names = secrets |> Enum.map(& &1.name) |> Enum.sort()

      Repo.with_org(org.id, fn ->
        for secret <- secrets do
          Repo.insert!(
            %Approval{
              org_id: org.id,
              repository_id: repo.id,
              environment: build.environment,
              secret_id: secret.id,
              approved_by_id: principal.id
            },
            on_conflict: :nothing,
            conflict_target: [:org_id, :repository_id, :environment, :secret_id]
          )
        end

        Audit.record!(org.id, "build.secrets_approved",
          principal_id: principal.id,
          subject: build,
          data: %{secrets: names, repository: repo.path, environment: build.environment}
        )
      end)

      source = %{
        tree: build.tree,
        ref: build.ref,
        commit: build.commit,
        digests: %{build.environment => build.digest}
      }

      task = build.task_id && %{id: build.task_id}
      {:ok, create(org, principal, repo, build.environment, source, task: task, secrets: names)}
    end
  end

  def approve(%Scope{principal: %{role: "owner"}}, _id, _names), do: {:error, :no_secrets}
  def approve(_scope, _id, _names), do: {:error, :not_an_owner}

  @doc "The organization's approvals of secrets for environments, with names."
  def approvals(%Scope{org: org}) do
    Repo.with_org(org.id, fn ->
      Repo.all(
        from a in Approval,
          join: r in Repository,
          on: r.id == a.repository_id,
          join: s in Bree.Secrets.Secret,
          on: s.id == a.secret_id,
          order_by: [r.path, a.environment, s.name],
          select: %{
            id: a.id,
            repository: r.path,
            environment: a.environment,
            secret: s.name,
            approved_by_id: a.approved_by_id,
            approved_at: a.inserted_at
          }
      )
    end)
  end

  @doc "Revokes an approval: later builds of its environment no longer receive the secret."
  def revoke(%Scope{org: org, principal: %{role: "owner"} = principal} = scope, id) do
    case Enum.find(approvals(scope), &(&1.id == id)) do
      nil ->
        {:error, :not_found}

      approval ->
        Repo.with_org(org.id, fn ->
          Repo.delete_all(from a in Approval, where: a.id == ^id)

          Audit.record!(org.id, "build.secrets_revoked",
            principal_id: principal.id,
            data: Map.take(approval, [:repository, :environment, :secret])
          )
        end)

        {:ok, approval}
    end
  end

  def revoke(_scope, _id), do: {:error, :not_an_owner}

  @doc "The names of the secrets approved for an environment of a repository."
  def approved_secrets(org_id, repository_id, environment) do
    Repo.all(
      from a in Approval,
        join: s in Bree.Secrets.Secret,
        on: s.id == a.secret_id,
        where:
          a.org_id == ^org_id and a.repository_id == ^repository_id and
            a.environment == ^environment,
        select: s.name
    )
  end

  defp known_secrets(org_id, names) do
    own = Repo.with_org(org_id, fn -> Bree.Secrets.own_for_org(org_id) end)
    by_name = Map.new(own, &{&1.name, &1})

    case Enum.reject(Enum.uniq(names), &is_map_key(by_name, &1)) do
      [] -> {:ok, Enum.map(Enum.uniq(names), &by_name[&1])}
      [name | _] -> {:error, {:unknown_secret, name}}
    end
  end

  @doc "Stops a running build: for an owner, or whoever started it."
  def cancel(%Scope{org: org, principal: principal}, id) do
    with %Build{} = build <- get(org.id, id) || {:error, :not_found},
         true <-
           principal.role == "owner" || build.principal_id == principal.id || {:error, :forbidden},
         true <- build.status in ["building", "warming"] || {:error, :not_running} do
      Repo.with_org(org.id, fn ->
        build = Run.cancel(org, build)
        Audit.record!(org.id, "build.cancelled", principal_id: principal.id, subject: build)
        {:ok, build}
      end)
    end
  end

  defp now, do: DateTime.utc_now()
end
