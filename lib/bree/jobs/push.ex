defmodule Bree.Jobs.Push do
  @moduledoc """
  A push to a branch of a connected repository (ADRs 0017, 0022): builds the
  environments it changed. One per delivery and repository.
  """
  use Oban.Worker,
    queue: :events,
    max_attempts: 5,
    unique: [period: :infinity, keys: [:delivery, :repository_id]]

  require Logger
  alias Bree.{Builds, Jobs, Repo}
  alias Bree.Git.Repository

  @doc "The job for a delivery's push to `repo`."
  def for(%Repository{} = repo, provider, delivery_id, branch) do
    new(%{
      org_id: repo.org_id,
      repository_id: repo.id,
      provider: provider,
      delivery: delivery_id,
      branch: branch
    })
  end

  @impl true
  def perform(%Oban.Job{args: %{"repository_id" => id, "branch" => branch}} = job) do
    Jobs.in_org(job, fn ->
      case Repo.get(Repository, id) do
        nil ->
          :ok

        repo ->
          meta = [org_id: repo.org_id, repository: repo.path, branch: branch]

          with :ok <- active(repo, meta),
               :ok <- build(repo, branch, meta) do
            case Bree.Extensions.Hosting.pushed(repo, branch, job.args["delivery"]) do
              :ok -> :ok
              {:error, e} -> {:error, "recording #{repo.path}'s head failed: #{inspect(e)}"}
            end
          else
            :skip -> :ok
            error -> error
          end
      end
    end)
  end

  defp active(repo, meta) do
    case Bree.Git.check_active(repo) do
      :ok ->
        :ok

      {:error, why} ->
        Logger.info("push: nothing is built: #{why}", meta)
        :skip
    end
  end

  defp build(repo, branch, meta) do
    case Builds.on_push(repo, branch) do
      {:ok, []} ->
        Logger.info("push: every environment is built already", meta)

      {:ok, ids} ->
        Logger.info("push: building #{length(ids)} environments", meta)

      {:error, e} ->
        {:error, "fetching #{branch} of #{repo.path} failed: #{inspect(e)}"}
    end
  end
end
