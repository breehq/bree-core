defmodule Bree.GitHub.Threads do
  @moduledoc """
  Issues and pull requests as conversations (ADR 0036). A webhook delivery
  that mentions Bree is recorded once (`record/4`), in the transaction that
  takes the delivery, with the job that takes in its thread's mentions
  (`Bree.Jobs.GitHubMentions`). Unlike a Slack thread, a GitHub thread keeps
  no process: jobs and the database hold everything, and each job that
  writes to a thread holds its claim (`Bree.GitHub.Lock`).

  The rest of the core tells a thread what to post through the hooks here:
  a front agent's run ended, a message never reached it, a task changed.
  """
  import Ecto.Query
  require Logger

  alias Bree.{Agents, Jobs, Repo}
  alias Bree.Agents.Agent
  alias Bree.Git.{Connection, Repository}
  alias Bree.GitHub.{Mention, Mentions, Post, Thread}
  alias Bree.Jobs.{GitHubMentions, GitHubPost, GitHubTaskStatus}

  @doc """
  Records the mention a delivery through `connection` carries, if any, inside
  the caller's transaction (system scope). Only a connected, active
  repository's deliveries count.
  """
  def record(%Connection{status: "active"} = connection, delivery_id, event, payload) do
    with %Bree.GitApp{slug: slug} <- Bree.GitProviders.GitHub.App.get(),
         {:ok, m} <- Mentions.from_delivery(event, payload, slug),
         %Repository{} = repo <-
           Repo.one(
             from r in Repository,
               where:
                 r.connection_id == ^connection.id and r.external_id == ^m.repository and
                   r.status == "active"
           ) do
      now = DateTime.utc_now()

      row =
        m
        |> Map.drop([:repository])
        |> Map.merge(%{
          id: UUIDv7.generate(),
          org_id: repo.org_id,
          connection_id: connection.id,
          repository_id: repo.id,
          delivery: delivery_id,
          status: "received",
          attempts: 0,
          inserted_at: now,
          updated_at: now
        })

      case Repo.insert_all(Mention, [row],
             on_conflict: :nothing,
             conflict_target: [:connection_id, :source_kind, :source_id],
             returning: [:id]
           ) do
        {1, [%{id: id}]} ->
          Jobs.enqueue(GitHubMentions.for(repo.org_id, repo.id, m.number))

          Logger.info("github mention received",
            org_id: repo.org_id,
            delivery: delivery_id,
            repository: repo.path,
            number: m.number,
            github_mention: id
          )

        _ ->
          :ok
      end
    end

    :ok
  end

  def record(_connection, _delivery_id, _event, _payload), do: :ok

  def get(repository_id, number),
    do: Repo.get_by(Thread, repository_id: repository_id, number: number)

  def for_conversation(conversation_id),
    do: Repo.get_by(Thread, conversation_id: conversation_id)

  @doc "The front agent of a thread's conversation."
  def front_agent(%Thread{conversation_id: id}),
    do: Repo.one!(from a in Agent, where: a.conversation_id == ^id and a.kind == "front")

  ## Hooks from the rest of the core

  @doc "A front agent's run ended: its reply is owed to the conversation's issue or pull request."
  def run_ended(%Agent{kind: "front", conversation_id: id}, run) when is_binary(id) do
    with %Thread{} = thread <- for_conversation(id), do: owe(thread, "reply", run.id)
    :ok
  end

  def run_ended(_agent, _run), do: :ok

  @doc "A message never reached the front agent: the issue or pull request hears why."
  def message_failed(%Agent{kind: "front", conversation_id: id}, message) when is_binary(id) do
    with %Thread{} = thread <- for_conversation(id), do: owe(thread, "failure", message.id)
    :ok
  end

  def message_failed(_agent, _message), do: :ok

  @doc "A task changed: its status comment follows, at most once every few seconds."
  def task_changed(%{conversation_id: id} = task) when is_binary(id) do
    if for_conversation(id), do: Jobs.enqueue(GitHubTaskStatus.for(task))
    :ok
  end

  def task_changed(_task), do: :ok

  defp owe(thread, kind, subject_id) do
    now = DateTime.utc_now()

    Repo.insert_all(
      Post,
      [
        %{
          id: UUIDv7.generate(),
          org_id: thread.org_id,
          repository_id: thread.repository_id,
          number: thread.number,
          kind: kind,
          subject_id: subject_id,
          status: "pending",
          inserted_at: now,
          updated_at: now
        }
      ],
      on_conflict: :nothing,
      conflict_target: [:kind, :subject_id]
    )

    Jobs.enqueue(GitHubPost.for(thread.org_id, kind, subject_id))
  end

  ## For the sweeper

  @doc "Threads with mentions still waiting to be handled after `older_than_s`: `{org_id, repository_id, number}`."
  def stalled(older_than_s) do
    cutoff = DateTime.add(DateTime.utc_now(), -older_than_s)

    Repo.system(fn ->
      Repo.all(
        from m in Mention,
          join: c in Connection,
          on: c.id == m.connection_id,
          where: m.status == "received" and m.updated_at < ^cutoff and c.status == "active",
          distinct: true,
          limit: 200,
          select: {m.org_id, m.repository_id, m.number}
      )
    end)
  end

  @doc "Replies and failures still owed after `older_than_s`, whose runs have ended: `{org_id, kind, subject_id}`."
  def unposted(older_than_s) do
    cutoff = DateTime.add(DateTime.utc_now(), -older_than_s)

    Repo.system(fn ->
      Repo.all(
        from p in Post,
          left_join: r in Agents.Run,
          on: r.id == p.subject_id and p.kind == "reply",
          where:
            p.kind in ["reply", "failure"] and p.status in ["pending", "posting"] and
              p.updated_at < ^cutoff and (p.kind == "failure" or r.status != "running"),
          order_by: p.inserted_at,
          limit: 200,
          select: {p.org_id, p.kind, p.subject_id}
      )
    end)
  end

  @doc "Task status comments still owed after `older_than_s`: `{org_id, task_id}`."
  def unposted_tasks(older_than_s) do
    cutoff = DateTime.add(DateTime.utc_now(), -older_than_s)

    Repo.system(fn ->
      Repo.all(
        from p in Post,
          where:
            p.kind == "task" and p.status in ["pending", "posting"] and p.updated_at < ^cutoff,
          limit: 200,
          select: {p.org_id, p.subject_id}
      )
    end)
  end
end
