defmodule Bree.Jobs.GitHubPost do
  @moduledoc """
  Brings a post on an issue or pull request up to date (ADR 0036): creates
  or edits a mention's comment, or says a ping, a failure or a reply once.
  One waiting per post, holding the thread while it works; an edit is
  enqueued a few seconds out, so changes close together make one edit.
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

  def for(org_id, kind, subject_id, opts \\ []),
    do: new(%{org_id: org_id, kind: kind, subject_id: subject_id}, opts)

  @impl true
  def perform(%Oban.Job{args: %{"kind" => kind, "subject_id" => subject}} = job) do
    Jobs.in_org(job, fn ->
      case Repo.get_by(Post, kind: kind, subject_id: subject) do
        %Post{kind: k, status: s} = post when k == "mention" or s in ["pending", "posting"] ->
          Lock.with_thread(post.org_id, post.repository_id, post.number, fn ->
            Posting.deliver(Repo.reload!(post), job.attempt >= job.max_attempts)
          end)

        _ ->
          :ok
      end
    end)
  end
end
