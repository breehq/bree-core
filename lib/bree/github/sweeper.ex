defmodule Bree.GitHub.Sweeper do
  @moduledoc """
  Hands back what was recorded on GitHub threads and never finished, such as
  across a restart: mentions not yet taken in, comments not yet posted, and
  mentions' comments owed an edit (ADR 0036). Run every minute
  (`Bree.Jobs.Sweep`).
  """
  require Logger
  alias Bree.Jobs
  alias Bree.GitHub.Threads
  alias Bree.Jobs.{GitHubMentions, GitHubPost}

  @older_than_s 30

  def sweep(older_than_s \\ @older_than_s) do
    for {org_id, repository_id, number} <- Threads.stalled(older_than_s) do
      Logger.info("handing stalled github mentions back to their thread",
        org_id: org_id,
        number: number
      )

      Jobs.enqueue(GitHubMentions.for(org_id, repository_id, number))
    end

    for {org_id, kind, subject_id} <- Threads.unposted(older_than_s) do
      Logger.info("handing an unposted github #{kind} back to its thread", org_id: org_id)
      Jobs.enqueue(GitHubPost.for(org_id, kind, subject_id))
    end

    for {org_id, mention_id} <- Threads.owed(older_than_s) do
      Logger.info("handing an owed github comment back to its thread",
        org_id: org_id,
        github_mention: mention_id
      )

      Jobs.enqueue(GitHubPost.for(org_id, "mention", mention_id))
    end

    :ok
  end
end
