defmodule Bree.Jobs.GitHubMentions do
  @moduledoc """
  Takes in an issue's or pull request's mentions of Bree, in order
  (ADR 0036), holding the thread while it works. One waits per thread.
  """
  use Oban.Worker,
    queue: :events,
    max_attempts: 10,
    unique: [
      period: :infinity,
      keys: [:repository_id, :number],
      states: [:available, :scheduled, :retryable]
    ]

  alias Bree.Jobs
  alias Bree.GitHub.{Intake, Lock}

  def for(org_id, repository_id, number),
    do: new(%{org_id: org_id, repository_id: repository_id, number: number})

  @impl true
  def perform(%Oban.Job{args: %{"org_id" => org, "repository_id" => repo, "number" => n}} = job) do
    Jobs.in_org(job, fn -> Lock.with_thread(org, repo, n, fn -> Intake.take_in(repo, n) end) end)
  end
end
