defmodule Bree.GitHub.Threads do
  @moduledoc """
  Issues and pull requests as conversations (ADR 0036). A webhook delivery
  that mentions Bree is recorded once (`record/4`), in the transaction that
  takes the delivery, with the job that takes in its thread's mentions
  (`Bree.Jobs.GitHubMentions`). Unlike a Slack thread, a GitHub thread keeps
  no process: jobs and the database hold everything, and each job that
  writes to a thread holds its claim (`Bree.GitHub.Lock`).

  The rest of the core tells a thread what to post through the hooks here:
  a front agent's run ended, a message never reached it, a front agent
  started or continued a task, a task changed. Each mention's comment
  (`Bree.GitHub.Posting`) shows the reply to it and the status of the tasks
  it started or continued.
  """
  import Ecto.Query
  require Logger

  alias Bree.{Agents, Jobs, Repo}
  alias Bree.Agents.Agent
  alias Bree.Conversations.Message
  alias Bree.Git.{Connection, Repository}
  alias Bree.GitHub.{Mention, Mentions, Post, Posting, TaskBlock, Thread}
  alias Bree.Jobs.{GitHubMentions, GitHubPost}
  alias Bree.Tasks.Task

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

  @doc """
  A front agent's run ended: its reply goes in the comment of the mention it
  belongs to. A run belongs to the latest mention whose message it took in;
  a run that took in only tasks' outcomes, relayed by the core, belongs to
  the mention whose comment shows those tasks. A run no mention owns is
  answered in a comment of its own.
  """
  def run_ended(%Agent{kind: "front", conversation_id: id}, run) when is_binary(id) do
    with %Thread{} = thread <- for_conversation(id) do
      case mention_for_run(thread, run) do
        {%Mention{} = mention, tasks} -> attach_run(thread, mention, run, tasks)
        nil -> owe(thread, "reply", run.id)
      end
    end

    :ok
  end

  def run_ended(_agent, _run), do: :ok

  @doc "A message never reached the front agent: the issue or pull request hears why."
  def message_failed(%Agent{kind: "front", conversation_id: id}, message) when is_binary(id) do
    with %Thread{} = thread <- for_conversation(id), do: owe(thread, "failure", message.id)
    :ok
  end

  def message_failed(_agent, _message), do: :ok

  @doc """
  The front agent of `conversation_id` started or continued a task: its
  status block moves to the comment of the mention the agent is answering.
  """
  def task_delegated(task, conversation_id) when is_binary(conversation_id) do
    with %Thread{} = thread <- for_conversation(conversation_id),
         %Mention{} = mention <- delegating_mention(thread) do
      place(thread, task, mention)
    end

    :ok
  end

  def task_delegated(_task, _conversation_id), do: :ok

  @doc "A task changed: the comment showing its status follows, at most once every few seconds."
  def task_changed(%{id: task_id} = task) do
    case current_block(task_id) do
      %TaskBlock{post_id: post_id} ->
        owe_edit(post_id)

      nil ->
        with id when is_binary(id) <- task.conversation_id,
             %Thread{} = thread <- for_conversation(id),
             %Mention{} = mention <- delegating_mention(thread) do
          place(thread, task, mention)
        end
    end

    :ok
  end

  defp owe(thread, kind, subject_id, extra \\ %{}) do
    now = DateTime.utc_now()

    Repo.insert_all(
      Post,
      [
        Map.merge(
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
          },
          extra
        )
      ],
      on_conflict: :nothing,
      conflict_target: [:kind, :subject_id]
    )

    Jobs.enqueue(GitHubPost.for(thread.org_id, kind, subject_id))
  end

  ## Which mention

  @doc """
  The mention a front agent's run belongs to, with the tasks whose outcomes
  it took in when it took in no mention: `{mention, tasks}`, or nil.
  """
  def mention_for_run(%Thread{} = thread, run) do
    mention =
      Repo.one(
        from m in Mention,
          join: msg in Message,
          on: msg.id == m.message_id,
          where:
            msg.run_id == ^run.id and m.repository_id == ^thread.repository_id and
              m.number == ^thread.number,
          order_by: [desc: m.source_created_at, desc: m.inserted_at],
          limit: 1
      )

    if mention do
      {mention, []}
    else
      tasks = relayed_tasks(run.id)

      case showing(thread, tasks) do
        nil -> nil
        mention -> {mention, tasks}
      end
    end
  end

  @doc "The mention whose comment says why `message` never reached the agent, or nil."
  def mention_for_message(%Thread{} = thread, %Message{} = message) do
    case Repo.get_by(Mention, message_id: message.id) do
      %Mention{} = mention ->
        mention

      nil ->
        if message.source == "core" and is_binary(message.key),
          do: showing(thread, tasks_for_keys([message.key]))
    end
  end

  @doc "The tasks whose outcomes the core relayed to a front agent's run."
  def relayed_tasks(run_id) do
    Repo.all(
      from m in Message,
        where: m.run_id == ^run_id and m.source == "core" and not is_nil(m.key),
        select: m.key
    )
    |> tasks_for_keys()
  end

  defp tasks_for_keys(keys) do
    ids = fn prefix ->
      for "" <> key <- keys,
          String.starts_with?(key, prefix),
          {:ok, id} <- [Ecto.UUID.cast(String.replace_prefix(key, prefix, ""))],
          do: id
    end

    runs = ids.("run-ended:")
    messages = ids.("message-failed:")

    agent_ids =
      Repo.all(from r in Agents.Run, where: r.id in ^runs, select: r.agent_id) ++
        Repo.all(from m in Message, where: m.id in ^messages, select: m.agent_id)

    Repo.all(from t in Task, where: t.agent_id in ^agent_ids, order_by: t.inserted_at)
  end

  # The latest mention on the thread whose comment shows one of the tasks.
  defp showing(_thread, []), do: nil

  defp showing(thread, tasks) do
    ids = Enum.map(tasks, & &1.id)

    Repo.one(
      from b in TaskBlock,
        join: p in Post,
        on: p.id == b.post_id,
        join: m in Mention,
        on: m.id == p.subject_id,
        where:
          b.task_id in ^ids and is_nil(b.moved_to_id) and
            p.repository_id == ^thread.repository_id and p.number == ^thread.number,
        order_by: [desc: m.source_created_at, desc: m.inserted_at],
        limit: 1,
        select: m
    )
  end

  # The mention the front agent is answering: its open run's, else its last run's, else the latest.
  defp delegating_mention(thread) do
    front = front_agent(thread)
    run = Agents.open_run(front.id) || Agents.latest_run(front.id)

    case run && mention_for_run(thread, run) do
      {mention, _tasks} ->
        mention

      _ ->
        Repo.one(
          from m in Mention,
            where:
              m.repository_id == ^thread.repository_id and m.number == ^thread.number and
                m.status == "routed",
            order_by: [desc: m.source_created_at, desc: m.inserted_at],
            limit: 1
        )
    end
  end

  ## A mention's comment

  @doc "The mention's comment, made owed when missing; it's created on GitHub once its reply is ready."
  def ensure_post(%Thread{} = thread, %Mention{} = mention) do
    now = DateTime.utc_now()

    Repo.insert_all(
      Post,
      [
        %{
          id: UUIDv7.generate(),
          org_id: thread.org_id,
          repository_id: thread.repository_id,
          number: thread.number,
          kind: "mention",
          subject_id: mention.id,
          status: "pending",
          inserted_at: now,
          updated_at: now
        }
      ],
      on_conflict: :nothing,
      conflict_target: [:kind, :subject_id]
    )

    Repo.get_by!(Post, kind: "mention", subject_id: mention.id)
  end

  # The reply shown is the latest; a run that said nothing replaces nothing.
  defp attach_run(thread, mention, run, tasks) do
    says? = Posting.reply_text(run) != nil
    post = ensure_post(thread, mention)
    now = DateTime.utc_now()

    {:ok, post} =
      Repo.transact(fn ->
        post = lock(post)
        newer? = is_nil(post.reply_at) or DateTime.compare(run.started_at, post.reply_at) != :lt
        first? = is_nil(post.run_id) and is_nil(post.message_id)

        if newer? and (says? or first?) do
          ping? =
            tasks != [] and says? and is_binary(post.comment_id) and post.replied_at != nil and
              DateTime.diff(now, post.replied_at, :millisecond) > Posting.ping_after_ms()

          if ping?, do: owe(thread, "ping", run.id, %{parent_id: post.id})

          {:ok,
           change!(post,
             run_id: run.id,
             message_id: nil,
             reply_at: run.started_at,
             owed_at: now,
             replied_at: if(post.comment_id, do: now, else: post.replied_at)
           )}
        else
          {:ok, change!(post, owed_at: now)}
        end
      end)

    Logger.info("the front agent's run answers a github mention",
      org_id: thread.org_id,
      run_id: run.id,
      github_mention: mention.id,
      github_post: post.id,
      conversation_id: thread.conversation_id,
      relayed: tasks != []
    )

    Jobs.enqueue(GitHubPost.for(thread.org_id, "mention", mention.id))
  end

  @doc "Shows why `message` never reached the agent in the mention's comment; returns the post."
  def attach_failure(thread, mention, message) do
    post = ensure_post(thread, mention)
    now = DateTime.utc_now()

    {:ok, post} =
      Repo.transact(fn ->
        post = lock(post)

        {:ok,
         change!(post,
           run_id: nil,
           message_id: message.id,
           reply_at: now,
           owed_at: now,
           replied_at: if(post.comment_id, do: now, else: post.replied_at)
         )}
      end)

    post
  end

  defp lock(post), do: Repo.one!(from p in Post, where: p.id == ^post.id, lock: "FOR UPDATE")
  defp change!(post, changes), do: post |> Ecto.Changeset.change(changes) |> Repo.update!()

  @doc "The posts with blocks that point to `post`, now that it has a link, are owed an edit."
  def owe_pointers(%Post{id: id}) do
    Repo.all(from b in TaskBlock, where: b.moved_to_id == ^id, distinct: true, select: b.post_id)
    |> Enum.each(&owe_edit/1)
  end

  ## Task status blocks

  defp current_block(task_id),
    do: Repo.one(from b in TaskBlock, where: b.task_id == ^task_id and is_nil(b.moved_to_id))

  # The task's block goes in the mention's comment; one it was in before keeps a line pointing on.
  defp place(thread, task, mention) do
    post = ensure_post(thread, mention)
    now = DateTime.utc_now()

    {:ok, owed} =
      Repo.transact(fn ->
        Repo.one!(from t in Task, where: t.id == ^task.id, lock: "FOR UPDATE", select: t.id)

        case current_block(task.id) do
          %TaskBlock{post_id: id} when id == post.id ->
            {:ok, [post.id]}

          current ->
            if current,
              do: current |> Ecto.Changeset.change(moved_to_id: post.id) |> Repo.update!()

            Repo.insert_all(
              TaskBlock,
              [
                %{
                  id: UUIDv7.generate(),
                  org_id: task.org_id,
                  task_id: task.id,
                  post_id: post.id,
                  inserted_at: now,
                  updated_at: now
                }
              ],
              on_conflict: [set: [moved_to_id: nil, updated_at: now]],
              conflict_target: [:task_id, :post_id]
            )

            Logger.info("a task's status shows in a github mention's comment",
              org_id: task.org_id,
              task_id: task.id,
              github_mention: mention.id,
              github_post: post.id,
              moved_from: current && current.post_id
            )

            {:ok, [post.id | if(current, do: [current.post_id], else: [])]}
        end
      end)

    Enum.each(owed, &owe_edit/1)
  end

  # Edits wait a few seconds, so changes close together make one edit.
  defp owe_edit(post_id) do
    now = DateTime.utc_now()

    {_, posts} =
      Repo.update_all(
        from(p in Post,
          where: p.id == ^post_id,
          select: p,
          update: [set: [owed_at: fragment("COALESCE(?, ?)", p.owed_at, ^now)]]
        ),
        []
      )

    for post <- posts,
        do:
          Jobs.enqueue(
            GitHubPost.for(post.org_id, "mention", post.subject_id,
              schedule_in: div(Posting.card_ms(), 1000)
            )
          )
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

  @doc "Once-posts still owed after `older_than_s`, whose runs have ended: `{org_id, kind, subject_id}`."
  def unposted(older_than_s) do
    cutoff = DateTime.add(DateTime.utc_now(), -older_than_s)

    Repo.system(fn ->
      Repo.all(
        from p in Post,
          left_join: r in Agents.Run,
          on: r.id == p.subject_id and p.kind == "reply",
          where:
            p.kind in ["reply", "failure", "ping"] and p.status in ["pending", "posting"] and
              p.updated_at < ^cutoff and (p.kind != "reply" or r.status != "running"),
          order_by: p.inserted_at,
          limit: 200,
          select: {p.org_id, p.kind, p.subject_id}
      )
    end)
  end

  @doc "Mentions' comments owed a creation or an edit since before `older_than_s`: `{org_id, mention_id}`."
  def owed(older_than_s) do
    cutoff = DateTime.add(DateTime.utc_now(), -older_than_s)

    Repo.system(fn ->
      Repo.all(
        from p in Post,
          where: p.kind == "mention" and p.owed_at < ^cutoff,
          order_by: p.owed_at,
          limit: 200,
          select: {p.org_id, p.subject_id}
      )
    end)
  end
end
