defmodule Bree.Builds do
  @moduledoc """
  Environment builds (ADR 0016). An owner builds an environment from a source
  tree they've uploaded; `Bree.Builds.Run` builds its image with bree-builder,
  turns it into a template, runs the warm stage on Substrate and tags the
  result. When the build is ready, the environment's new workspaces start from
  it.

  Each build's events are broadcast on `Bree.PubSub` as
  `{:build_event, build_id, event}`; the last is `ready` or `failed`.
  """
  import Ecto.Query
  require Logger
  alias Bree.{Audit, Environments, Repo, Scope}
  alias Bree.Builds.{Build, Run}
  alias Bree.Environments.Environment

  @tree ~r/^[0-9a-f]{64}$/

  @doc """
  Starts a build of the environment named `name` from `tree`. Owners only.
  With `follow: true` the caller is subscribed to its events before it starts.
  """
  def start(scope, name, tree, opts \\ [])

  def start(%Scope{org: org, principal: %{role: "owner"} = principal}, name, tree, opts) do
    cond do
      not (is_binary(tree) and tree =~ @tree) ->
        {:error, :invalid_tree}

      env = Environments.get(org.id, name) ->
        build =
          Repo.with_org(org.id, fn ->
            build =
              Repo.insert!(%Build{
                org_id: org.id,
                environment_id: env.id,
                principal_id: principal.id,
                tree: tree,
                repository_id: opts[:source][:repository_id],
                ref: opts[:source][:ref],
                commit: opts[:source][:commit],
                status: "building"
              })

            Audit.record!(org.id, "build.started",
              principal_id: principal.id,
              subject: build,
              data: Map.merge(%{environment: env.name, tree: tree}, opts[:source] || %{})
            )

            build
          end)

        if opts[:follow], do: subscribe(build.id)
        {:ok, _} = Run.start(org, env, build)
        {:ok, build}

      true ->
        {:error, :not_found}
    end
  end

  def start(_scope, _name, _tree, _opts), do: {:error, :not_an_owner}

  @doc """
  Starts a build from a ref of one of the organization's repositories (its
  default branch when nil): the builder fetches it, then it builds like a tree.
  """
  def start_from_repository(scope, name, path, ref, opts \\ [])

  def start_from_repository(
        %Scope{org: org, principal: %{role: "owner"}} = scope,
        name,
        path,
        ref,
        opts
      ) do
    with %Environment{} <- Environments.get(org.id, name) || {:error, :not_found},
         {:ok, repo} <- Bree.Git.get_repository(org.id, path),
         {:ok, fetched} <- Bree.Git.fetch(repo, ref) do
      source = %{repository_id: repo.id, ref: fetched.ref, commit: fetched.commit}
      start(scope, name, fetched.tree, Keyword.put(opts, :source, source))
    end
  end

  def start_from_repository(_scope, _name, _path, _ref, _opts), do: {:error, :not_an_owner}

  def subscribe(build_id), do: Phoenix.PubSub.subscribe(Bree.PubSub, topic(build_id))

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

  @doc "An environment's latest builds, newest first."
  def list(org_id, %Environment{id: env_id}, limit \\ 20) do
    Repo.with_org(org_id, fn ->
      Repo.all(
        from b in Build,
          where: b.org_id == ^org_id and b.environment_id == ^env_id,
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

  @doc false
  def update!(%Build{} = build, changes) do
    Repo.with_org(build.org_id, fn ->
      build |> Ecto.Changeset.change(changes) |> Repo.update!()
    end)
  end

  @doc false
  def mark_ready(%Build{} = build, changes) do
    build =
      Repo.with_org(build.org_id, fn ->
        build =
          build
          |> Ecto.Changeset.change(
            Keyword.merge(changes, status: "ready", error: nil, finished_at: now())
          )
          |> Repo.update!()

        Repo.update_all(from(e in Environment, where: e.id == ^build.environment_id),
          set: [build_id: build.id, status: "ready", error: nil, updated_at: now()]
        )

        build
      end)

    Audit.record!(build.org_id, "build.ready",
      principal_id: build.principal_id,
      subject: build,
      data: %{template: build.template, warm_tag: build.warm_tag, image: build.image}
    )

    build
  end

  @doc false
  def mark_failed(%Build{} = build, error) do
    build = update!(build, status: "failed", error: error, finished_at: now())

    Audit.record!(build.org_id, "build.failed",
      principal_id: build.principal_id,
      subject: build,
      outcome: "error",
      data: %{error: error}
    )

    build
  end

  @doc "Fails builds a restart interrupted: their run ended with the core."
  def fail_interrupted do
    Repo.system(fn ->
      Repo.update_all(
        from(b in Build, where: b.status in ["building", "warming"]),
        set: [
          status: "failed",
          error: "the build was interrupted when Bree restarted; build again",
          finished_at: now(),
          updated_at: now()
        ]
      )
    end)
  end

  defp now, do: DateTime.utc_now()
end
