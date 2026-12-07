defmodule Bree.Runtimes do
  @moduledoc """
  Organizations' runtimes on Substrate (ADR 0012): the atespace, and the
  template front agents, and tasks in a repository without definitions, start
  from. Other tasks start from their environment's build (ADR 0019).
  """
  import Ecto.Query
  alias Bree.Repo
  alias Bree.Accounts.Organization
  alias Bree.Jobs
  alias Bree.Jobs.ProvisionRuntime
  alias Bree.Runtimes.{Runtime, Spec}

  @doc "The organization's runtime, or nil."
  def get(org_id), do: Repo.with_org(org_id, fn -> Repo.get(Runtime, org_id) end)

  @doc """
  Makes sure the organization's runtime is built from the current spec,
  enqueueing its provisioning if it isn't. Safe to call repeatedly.
  """
  def ensure(%Organization{} = org) do
    runtime =
      Repo.with_org(org.id, fn ->
        Repo.get(Runtime, org.id) ||
          Repo.insert!(%Runtime{org_id: org.id, status: "provisioning"}, on_conflict: :nothing)
      end)

    case Spec.current() do
      {:ok, spec} ->
        if runtime.spec_digest != spec.digest,
          do: Jobs.enqueue(ProvisionRuntime.for(org, spec.digest))

        {:ok, runtime}

      {:error, error} ->
        mark_failed(org.id, org.id, error)
        {:error, error}
    end
  end

  @doc "Retries a failed runtime."
  def retry(%Organization{} = org) do
    Repo.with_org(org.id, fn ->
      Repo.update_all(from(r in Runtime, where: r.org_id == ^org.id and r.status == "failed"),
        set: [status: "provisioning", error: nil, updated_at: DateTime.utc_now()]
      )
    end)

    ensure(org)
  end

  @doc "The template an agent of `org` starts from, or why it can't start yet."
  @spec for_agent(Organization.t()) ::
          {:ok, String.t()} | {:wait, String.t()} | {:error, Bree.Agents.SetupError.t()}
  def for_agent(%Organization{} = org) do
    case get(org.id) do
      %Runtime{template: template} when is_binary(template) ->
        {:ok, template}

      %Runtime{status: "failed", error: error} ->
        {:error,
         %Bree.Agents.SetupError{
           code: "runtime_failed",
           message: "the organization's runtime couldn't be set up: #{error}"
         }}

      %Runtime{} ->
        {:wait, "the organization's runtime is still being set up"}

      nil ->
        ensure(org)
        {:wait, "the organization's runtime is being set up"}
    end
  end

  @doc false
  def mark_ready(org_id, _id, template, digest) do
    set_fields(org_id, status: "ready", template: template, spec_digest: digest, error: nil)
  end

  @doc false
  def mark_failed(org_id, _id, error) do
    Repo.with_org(org_id, fn ->
      case Repo.get(Runtime, org_id) do
        # A runtime that already serves a template keeps serving it.
        %Runtime{template: t} when is_binary(t) -> set_fields(org_id, error: error)
        _ -> set_fields(org_id, status: "failed", error: error)
      end
    end)
  end

  defp set_fields(org_id, changes) do
    Repo.with_org(org_id, fn ->
      Repo.update_all(from(r in Runtime, where: r.org_id == ^org_id),
        set: Keyword.put(changes, :updated_at, DateTime.utc_now())
      )
    end)
  end

  @doc "Provisions organizations' runtimes that are missing, unfinished, or built from an older spec."
  def sweep do
    case Spec.current() do
      {:ok, spec} ->
        for org <- needing_work(spec.digest), do: ensure(org)
        :ok

      {:error, error} ->
        {:error, "can't provision runtimes: #{error}"}
    end
  end

  @doc "Organizations whose runtime is missing, unfinished or behind the spec."
  def needing_work(digest) do
    Repo.system(fn ->
      Repo.all(
        from o in Organization,
          left_join: r in Runtime,
          on: r.org_id == o.id,
          where:
            is_nil(r.org_id) or
              (r.status != "failed" and (is_nil(r.spec_digest) or r.spec_digest != ^digest)),
          select: o
      )
    end)
  end
end
