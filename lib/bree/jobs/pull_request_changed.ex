defmodule Bree.Jobs.PullRequestChanged do
  @moduledoc """
  A pull request of a connected repository was closed, merged or reopened
  (ADR 0032). Deliveries can arrive out of order, so it reads the pull
  request's state now and records that on its tasks. One per delivery and
  repository.
  """
  use Oban.Worker,
    queue: :events,
    max_attempts: 5,
    unique: [period: :infinity, keys: [:delivery, :repository_id]]

  alias Bree.{Git, Jobs, Repo, Tasks}
  alias Bree.Accounts.Principal
  alias Bree.Git.Repository

  def for(%Repository{} = repo, provider, delivery_id, number) do
    new(%{
      org_id: repo.org_id,
      repository_id: repo.id,
      provider: provider,
      delivery: delivery_id,
      number: number,
      at: DateTime.to_iso8601(Bree.Clock.now())
    })
  end

  @impl true
  def perform(%Oban.Job{args: %{"repository_id" => id, "number" => number, "at" => at}} = job) do
    Jobs.in_org(job, fn ->
      with %Repository{} = repo <- Repo.get(Repository, id),
           bree = Repo.get_by!(Principal, org_id: repo.org_id, kind: "bree"),
           {:ok, pr} <- Git.pull_request(repo, bree, number) do
        {:ok, at, _} = DateTime.from_iso8601(at)
        Tasks.pull_request_changed(repo, number, pr.state, at)
      else
        nil -> :ok
        {:error, message} -> {:error, "reading pull request ##{number}: #{message}"}
      end
    end)
  end
end
