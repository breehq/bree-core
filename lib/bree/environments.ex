defmodule Bree.Environments do
  @moduledoc """
  An organization's environments (ADR 0014): definitions of the workspaces its
  tasks run in. Each has a template, built from its spec by
  `Bree.Runtimes.Provisioner`; environments with the same spec share one.
  """
  import Ecto.Query
  alias Bree.{Audit, Repo, Runtimes, Scope}
  alias Bree.Accounts.Organization
  alias Bree.Environments.Environment
  alias Bree.Runtimes.{Provisioner, Spec}

  @default "default"

  @doc "Creates an environment. Owners only. One that exists already is `:unchanged`."
  def create(%Scope{principal: %{role: "owner"}} = scope, name) do
    %{org: org, principal: principal} = scope

    case get(org.id, name) do
      %Environment{} = env ->
        {:ok, env, :unchanged}

      nil ->
        with {:ok, env} <- insert(org, name) do
          Audit.record!(org.id, "environment.created",
            principal_id: principal.id,
            subject: env,
            data: %{name: name}
          )

          ensure(env, org)
          {:ok, env, :created}
        end
    end
  end

  def create(_scope, _name), do: {:error, :not_an_owner}

  @doc "Gives a new organization its `default` environment."
  def create_default(%Organization{} = org) do
    {:ok, env} = Repo.with_org(org.id, fn -> insert(org, @default) end)
    ensure(env, org)
    env
  end

  defp insert(org, name) do
    Repo.with_org(org.id, fn ->
      %Environment{org_id: org.id, status: "provisioning"}
      |> Environment.changeset(%{name: name})
      |> Repo.insert()
    end)
  end

  def list(org_id) do
    Repo.with_org(org_id, fn ->
      Repo.all(from e in Environment, where: e.org_id == ^org_id, order_by: e.name)
    end)
  end

  def get(org_id, name) when is_binary(name),
    do: Repo.with_org(org_id, fn -> Repo.get_by(Environment, org_id: org_id, name: name) end)

  def get(_org_id, _name), do: nil

  def get!(org_id, id),
    do: Repo.with_org(org_id, fn -> Repo.get_by!(Environment, org_id: org_id, id: id) end)

  @doc """
  The environment a new task works in: the one named, or the organization's
  only one. With several and no name, or a name that doesn't exist, the error
  lists the choices.
  """
  @spec for_task(Ecto.UUID.t(), String.t() | nil) :: {:ok, Environment.t()} | {:error, String.t()}
  def for_task(org_id, name) do
    envs = list(org_id)
    names = Enum.map_join(envs, ", ", & &1.name)

    cond do
      envs == [] ->
        {:error,
         "the organization has no environments; an owner can add one: bree environments create <name>"}

      name in [nil, ""] and length(envs) == 1 ->
        {:ok, hd(envs)}

      name in [nil, ""] ->
        {:error, "the organization has several environments (#{names}); name one"}

      env = Enum.find(envs, &(&1.name == name)) ->
        {:ok, env}

      true ->
        {:error, "no environment named #{name}; the organization has: #{names}"}
    end
  end

  @doc "The template a workspace of `env` starts from, or why it can't start yet."
  def template(%Environment{build_id: id} = env) when is_binary(id) do
    case Bree.Builds.get(env.org_id, id) do
      %{template: t, warm_tag: nil} -> {:ok, t}
      %{template: t, warm_tag: tag} -> {:ok, {t, tag}}
    end
  end

  def template(%Environment{template: t}) when is_binary(t), do: {:ok, t}

  def template(%Environment{status: "failed", name: name, error: error}),
    do: {:error, "the #{name} environment couldn't be set up: #{error}"}

  def template(%Environment{name: name}),
    do: {:wait, "the #{name} environment is still being set up"}

  @doc "Makes sure the environment's template is built from the current spec. Built environments start from their build instead."
  def ensure(%Environment{build_id: id}, _org) when is_binary(id), do: :ok

  def ensure(%Environment{} = env, %Organization{} = org) do
    case Spec.current() do
      {:ok, spec} ->
        if env.spec_digest != spec.digest and Runtimes.autostart?(),
          do:
            Provisioner.start(%{
              org: org,
              owner: __MODULE__,
              id: env.id,
              label: "environment #{env.name}"
            })

        :ok

      {:error, error} ->
        mark_failed(org.id, env.id, error)
        {:error, error}
    end
  end

  @doc "Retries a failed environment. Owners only."
  def retry(%Scope{org: org, principal: %{role: "owner"}}, name) do
    case get(org.id, name) do
      nil ->
        {:error, :not_found}

      env ->
        env =
          set(org.id, env.id,
            status: if(env.template, do: "ready", else: "provisioning"),
            error: nil
          )

        ensure(env, org)
        {:ok, env}
    end
  end

  def retry(_scope, _name), do: {:error, :not_an_owner}

  @doc false
  def mark_ready(org_id, id, template, digest),
    do: set(org_id, id, status: "ready", template: template, spec_digest: digest, error: nil)

  @doc false
  def mark_failed(org_id, id, error) do
    case get!(org_id, id) do
      # An environment that already serves a template keeps serving it.
      %Environment{template: t} when is_binary(t) -> set(org_id, id, error: error)
      _ -> set(org_id, id, status: "failed", error: error)
    end
  end

  defp set(org_id, id, changes) do
    Repo.with_org(org_id, fn ->
      Repo.update_all(from(e in Environment, where: e.id == ^id),
        set: Keyword.put(changes, :updated_at, DateTime.utc_now())
      )

      Repo.get!(Environment, id)
    end)
  end

  @doc "Environments whose template is missing or behind the spec, with their organizations. For the sweeper."
  def needing_work(digest) do
    Repo.system(fn ->
      Repo.all(
        from e in Environment,
          join: o in Organization,
          on: o.id == e.org_id,
          where:
            e.status != "failed" and is_nil(e.build_id) and
              (is_nil(e.spec_digest) or e.spec_digest != ^digest),
          select: {e, o}
      )
    end)
  end
end
