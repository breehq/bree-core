defmodule Bree.Jobs.GitHubPost do
  @moduledoc """
  Posts what's owed to an issue or pull request (ADR 0036): a front agent
  run's reply, or why a message never reached the agent. One per post,
  holding the thread while it works.
  """
  use Oban.Worker,
    queue: :events,
    max_attempts: 5,
    unique: [
      period: :infinity,
      keys: [:kind, :subject_id],
      states: [:available, :scheduled, :retryable]
    ]

  alias Bree.{Jobs, Repo}
  alias Bree.GitHub.{Lock, Post, Posting}

  def for(org_id, kind, subject_id),
    do: new(%{org_id: org_id, kind: kind, subject_id: subject_id})

  @impl true
  def perform(%Oban.Job{args: %{"kind" => kind, "subject_id" => subject}} = job) do
    Jobs.in_org(job, fn ->
      case Repo.get_by(Post, kind: kind, subject_id: subject) do
        %Post{status: s} = post when s in ["pending", "posting"] ->
          Lock.with_thread(post.org_id, post.repository_id, post.number, fn ->
            Posting.deliver(Repo.reload!(post), job.attempt >= job.max_attempts)
          end)

        _ ->
          :ok
      end
    end)
  end
end
