defmodule Bree.GitHub.Posting do
  @moduledoc """
  What Bree posts on an issue or a pull request (ADR 0036), as its app: each
  front agent run's reply, once, when the run ends; why a message never
  reached the agent; and one status comment per task, edited as the task
  changes, at most once every few seconds. Every post is claimed before
  GitHub is called (`Bree.GitHub.Post`), and the caller holds the thread
  (`Bree.GitHub.Lock`).

  A reply to a mention in a review comment goes in that review thread;
  anything else is a comment on the issue or pull request. Approvals are
  never posted: a task waiting on one says so, with its conversation's page.
  """
  import Ecto.Query
  require Logger

  alias Bree.{Agents, Audit, Builds, Repo}
  alias Bree.Accounts.Organization
  alias Bree.Approvals.Approval
  alias Bree.Conversations.Message
  alias Bree.Git.{Connection, Repository}
  alias Bree.GitHub.{Mention, Post, Text, Thread, Threads}
  alias Bree.GitProviders.GitHub.{App, Issues}

  ## Context

  @doc "What posting to a repository's thread needs: its organization, connection, repository and app."
  def context(%Repository{} = repo, number) do
    %{
      org: Repo.get!(Organization, repo.org_id),
      repo: repo,
      connection: Repo.get!(Connection, repo.connection_id),
      number: number,
      slug: (App.get() || %{slug: nil}).slug,
      client: nil
    }
  end

  @doc "The context with a client for the repository, made once."
  def client(%{client: nil} = ctx) do
    case Issues.client(ctx.connection, ctx.repo) do
      {:ok, client} -> %{ctx | client: client}
      {:error, e} -> raise "an installation token for #{ctx.repo.path}: #{inspect(e)}"
    end
  end

  def client(ctx), do: ctx

  ## Claims

  @doc """
  Takes the post for `{kind, subject}` before GitHub is called, so it's
  posted once: a post nobody has, or one only owed. `:taken` otherwise; a
  claim left by a job that stopped mid-call is given up then.
  """
  def claim(ctx, kind, subject_id) do
    now = DateTime.utc_now()

    {_, posts} =
      Repo.insert_all(
        Post,
        [
          %{
            id: UUIDv7.generate(),
            org_id: ctx.org.id,
            repository_id: ctx.repo.id,
            number: ctx.number,
            kind: kind,
            subject_id: subject_id,
            status: "posting",
            inserted_at: now,
            updated_at: now
          }
        ],
        on_conflict:
          from(p in Post,
            update: [set: [status: "posting", updated_at: ^now]],
            where: p.status == "pending"
          ),
        conflict_target: [:kind, :subject_id],
        returning: true
      )

    case posts do
      [post] ->
        {:ok, post}

      [] ->
        abandon(kind, subject_id, DateTime.add(now, -claim_ms(), :millisecond))
        :taken
    end
  end

  # A claim older than any call to GitHub lasts, with no answer kept, was
  # left by a job that stopped mid-call. GitHub may have the comment or not,
  # so it's given up: a missing comment is better than a second one.
  defp abandon(kind, subject_id, before) do
    {_, posts} =
      Repo.update_all(
        from(p in Post,
          where:
            p.kind == ^kind and p.subject_id == ^subject_id and p.status == "posting" and
              is_nil(p.comment_id) and p.updated_at < ^before,
          select: p
        ),
        set: [status: "abandoned", updated_at: DateTime.utc_now()]
      )

    for post <- posts do
      Logger.error(
        "a github #{kind} post was claimed and never confirmed; it may not have reached GitHub, and it won't be posted again",
        org_id: post.org_id,
        github_post: post.id,
        number: post.number
      )
    end
  end

  def save(%Post{} = post, changes), do: post |> Ecto.Changeset.change(changes) |> Repo.update!()

  @doc "Says `text` once as the post for `{kind, subject}`, in the review thread when given."
  def once(ctx, kind, subject_id, review_thread_id, text) do
    with {:ok, post} <- claim(ctx, kind, subject_id) do
      ctx = client(ctx)

      case say(ctx, review_thread_id, text) do
        {:ok, id} ->
          {:ok, save(post, status: "posted", comment_id: id)}

        {:error, e} ->
          Logger.error("posting a github #{kind} comment failed: #{inspect(e)}",
            org_id: ctx.org.id,
            repository: ctx.repo.path,
            number: ctx.number,
            github_post: post.id
          )

          save(post, status: "failed")
          {:error, e}
      end
    end
  end

  # A review thread's reply, or else a comment on the issue or pull request.
  defp say(ctx, nil, text), do: Issues.comment(ctx.client, ctx.number, out(ctx, text))

  defp say(ctx, review_thread_id, text) do
    case Issues.reply(ctx.client, ctx.number, review_thread_id, out(ctx, text)) do
      {:error, :not_found} -> say(ctx, nil, text)
      result -> result
    end
  end

  defp out(ctx, text), do: Text.outbound(text, ctx.slug)

  ## Reactions

  @doc "Where a mention can carry a reaction; a review's body can't."
  def target(%Mention{source_kind: "issue_comment", source_id: id}), do: {:issue_comment, id}
  def target(%Mention{source_kind: "review_comment", source_id: id}), do: {:review_comment, id}

  def target(%Mention{source_kind: k, number: n}) when k in ["issue", "pull_request"],
    do: {:issue, n}

  def target(%Mention{}), do: nil

  @doc "Reacts to a mention, best effort; returns the reaction's id or nil."
  def react(ctx, %Mention{} = m, content) do
    with target when target != nil <- target(m),
         ctx = client(ctx),
         {:ok, id} <- Issues.react(ctx.client, target, content) do
      id
    else
      nil ->
        nil

      {:error, e} ->
        Logger.warning("reacting #{content} to a github mention failed: #{inspect(e)}",
          org_id: ctx.org.id,
          github_mention: m.id
        )

        nil
    end
  end

  @doc "Takes the 👀 off mentions once they're answered."
  def eyes_off(ctx, mentions) do
    for %Mention{reaction_id: id} = m <- mentions, is_binary(id) do
      ctx = client(ctx)

      case Issues.unreact(ctx.client, target(m), id) do
        :ok ->
          :ok

        {:error, e} ->
          Logger.warning("taking the eyes off a github mention failed: #{inspect(e)}",
            org_id: ctx.org.id,
            github_mention: m.id
          )
      end

      m |> Ecto.Changeset.change(reaction_id: nil) |> Repo.update!()
    end

    :ok
  end

  ## Replies and failures

  @doc """
  Posts what's owed for `{kind, subject}`: a run's reply or a failed
  message's reason. `{:error, reason}` asks to be tried again; on the last
  attempt (`last?`) a failed post is given up.
  """
  def deliver(%Post{} = post, last?) do
    repo = Repo.get!(Repository, post.repository_id)
    ctx = context(repo, post.number)

    case post.kind do
      "reply" -> reply(ctx, post, last?)
      "failure" -> failure(ctx, post, last?)
    end
  end

  defp reply(ctx, post, last?) do
    run = Repo.get!(Agents.Run, post.subject_id)

    if run.status == "running" do
      :ok
    else
      mentions = mentions_of_run(run.id)

      with {:ok, post} <- claim(ctx, "reply", run.id) do
        case reply_text(run) do
          nil ->
            save(post, status: "empty")
            eyes_off(ctx, mentions)
            Logger.info("the front agent's run wrote nothing to post", run_id: run.id)
            :ok

          text ->
            ctx = client(ctx)
            place = mentions |> Enum.reverse() |> Enum.find_value(& &1.review_thread_id)

            case say(ctx, place, text) do
              {:ok, comment_id} ->
                post = save(post, status: "posted", comment_id: comment_id)
                eyes_off(ctx, mentions)
                posted(ctx, post, run)
                :ok

              {:error, e} ->
                retry(post, last?, "posting a reply to github failed: #{inspect(e)}",
                  run_id: run.id
                )
            end
        end
      else
        :taken -> :ok
      end
    end
  end

  defp posted(ctx, post, run) do
    thread = Threads.get(ctx.repo.id, ctx.number)

    Audit.record!(ctx.org.id, "github.posted",
      agent_id: run.agent_id,
      subject: post,
      data: %{
        repository: ctx.repo.path,
        number: ctx.number,
        comment_id: post.comment_id,
        run_id: run.id
      }
    )

    Logger.info("reply posted to github",
      org_id: ctx.org.id,
      run_id: run.id,
      repository: ctx.repo.path,
      number: ctx.number,
      conversation_id: thread && thread.conversation_id,
      github_post: post.id
    )

    Bree.Activity.publish(ctx.org.id, "github.reply", %{
      agent_id: run.agent_id,
      run_id: run.id,
      conversation_id: thread && thread.conversation_id,
      repository: ctx.repo.path,
      number: ctx.number
    })
  end

  defp retry(post, last?, message, meta) do
    Logger.error(message, [org_id: post.org_id, github_post: post.id] ++ meta)
    save(post, status: if(last?, do: "failed", else: "pending"))
    if last?, do: :ok, else: {:error, message}
  end

  defp mentions_of_run(run_id) do
    Repo.all(
      from m in Mention,
        join: msg in Message,
        on: msg.id == m.message_id,
        where: msg.run_id == ^run_id,
        order_by: m.source_created_at
    )
  end

  defp reply_text(run) do
    case Agents.run_text(run.id) do
      "" when run.status == "failed" ->
        "Something went wrong on my side, so I couldn't finish that. (Run `#{run.id}`.)"

      "" ->
        nil

      final ->
        final
    end
  end

  defp failure(ctx, post, last?) do
    message = Repo.get!(Message, post.subject_id)
    mentions = Repo.all(from m in Mention, where: m.message_id == ^message.id)

    with {:ok, post} <- claim(ctx, "failure", message.id) do
      eyes_off(ctx, mentions)
      for m <- mentions, do: react(ctx, m, "confused")
      ctx = client(ctx)
      place = Enum.find_value(mentions, & &1.review_thread_id)

      case say(ctx, place, failure_text(ctx, message)) do
        {:ok, id} ->
          save(post, status: "posted", comment_id: id)
          :ok

        {:error, e} ->
          retry(post, last?, "posting a failure to github failed: #{inspect(e)}",
            message_id: message.id
          )
      end
    else
      :taken -> :ok
    end
  end

  # What an owner can fix is said plainly; the detail stays in the logs and `bree orgs show`.
  defp failure_text(ctx, %{error_code: "runtime_failed"}),
    do:
      "I can't work in #{ctx.org.name} yet: its runtime failed to set up. An owner can retry with `bree orgs retry`."

  defp failure_text(ctx, %{error_code: "no_model_access"} = message) do
    provider = Bree.Models.provider_for(Repo.get!(Agents.Agent, message.agent_id).harness)

    "I can't work in #{ctx.org.name} yet: it has no model access. An owner adds it with `bree secrets set #{provider}`."
  end

  defp failure_text(_ctx, message),
    do: "I couldn't take that in because of a problem on my side: #{message.error}"

  ## Task status comments

  @doc """
  Posts or edits the task's status comment on its conversation's issue or
  pull request, if its text changed and the last edit was long enough ago;
  `{:snooze, seconds}` when it must wait.
  """
  def task_status(%Bree.Tasks.Task{} = task, %Thread{} = thread) do
    repo = Repo.get!(Repository, thread.repository_id)
    ctx = context(repo, thread.number)
    text = task_text(task, Repo.get!(Repository, task.repository_id), thread)
    digest = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

    case Repo.get_by(Post, kind: "task", subject_id: task.id) do
      %Post{status: "posted", digest: ^digest} ->
        :ok

      %Post{status: "posted", comment_id: id} = post when is_binary(id) ->
        wait = card_ms() - DateTime.diff(DateTime.utc_now(), post.updated_at, :millisecond)

        if wait > 0 do
          {:snooze, max(1, div(wait + 999, 1000))}
        else
          edit_status(client(ctx), post, task, text, digest)
        end

      %Post{status: "posting", comment_id: nil} = post ->
        if DateTime.diff(DateTime.utc_now(), post.updated_at, :millisecond) > claim_ms() do
          abandon("task", task.id, DateTime.add(DateTime.utc_now(), -claim_ms(), :millisecond))
          :ok
        else
          {:snooze, 2}
        end

      %Post{status: status} when status not in ["pending"] ->
        :ok

      _ ->
        new_status(ctx, task, text, digest)
    end
  end

  defp new_status(ctx, task, text, digest) do
    with {:ok, post} <- claim(ctx, "task", task.id) do
      ctx = client(ctx)

      case say(ctx, nil, text) do
        {:ok, id} ->
          post = save(post, status: "posted", comment_id: id, digest: digest)
          status_audit(ctx, "github.task_status_posted", post, task)
          :ok

        {:error, e} ->
          save(post, status: "pending")
          {:error, "posting a task's status to github failed: #{inspect(e)}"}
      end
    else
      :taken -> {:snooze, 2}
    end
  end

  defp edit_status(ctx, post, task, text, digest) do
    case Issues.edit(ctx.client, post.comment_id, out(ctx, text)) do
      :ok ->
        post = save(post, digest: digest, updated_at: DateTime.utc_now())
        status_audit(ctx, "github.task_status_edited", post, task)
        :ok

      {:error, :not_found} ->
        Logger.warning("a task's status comment is gone from github; it isn't posted again",
          org_id: ctx.org.id,
          task_id: task.id,
          github_post: post.id
        )

        save(post, digest: digest)
        :ok

      {:error, e} ->
        {:error, "editing a task's status on github failed: #{inspect(e)}"}
    end
  end

  defp status_audit(ctx, action, post, task) do
    Audit.record!(ctx.org.id, action,
      agent_id: task.agent_id,
      subject: post,
      data: %{
        repository: ctx.repo.path,
        number: ctx.number,
        comment_id: post.comment_id,
        task_id: task.id,
        status: task.status
      }
    )

    Logger.info(String.replace(action, "github.", "") |> String.replace("_", " "),
      org_id: ctx.org.id,
      task_id: task.id,
      repository: ctx.repo.path,
      number: ctx.number,
      conversation_id: task.conversation_id,
      github_post: post.id
    )
  end

  @doc "A task's status in words, with what a working task waits for."
  def status_label(task), do: status_label(task, waiting(task))

  defp status_label(task, waiting) do
    case {task.status, waiting} do
      {"working", {:building, _}} -> "🏗️ Building its environment"
      {"working", :setting_up} -> "⚙️ Setting up its workspace"
      {"working", {:approval, _}} -> "✋ Waiting for approval"
      {"working", _} -> "⏳ Working"
      {"idle", _} -> "✅ Done for now"
      {"failed", _} -> "❌ Failed"
      {"cancelled", _} -> "🚫 Closed"
      {"expired", _} -> "⌛ Expired: its sandbox was deleted"
      {other, _} -> other
    end
  end

  @doc false
  def task_text(task, task_repo, thread) do
    waiting = waiting(task)
    status = status_label(task, waiting)

    where =
      "`#{task_repo.path}`" <> if(task.branch, do: " on branch `#{task.branch}`", else: "")

    pr =
      if task.pull_request_url,
        do: " · [pull request ##{task.pull_request}](#{task.pull_request_url})",
        else: ""

    wait =
      case waiting do
        {:building, build} ->
          "Waiting for its build of the `#{build.environment}` environment: follow it with `bree builds follow #{build.id}`\n"

        :setting_up ->
          "Waiting for its workspace to be set up\n"

        {:approval, 1} ->
          "Waiting for a person's approval: decide on the conversation's page, or with `bree approvals`\n"

        {:approval, n} ->
          "Waiting for #{n} approvals: decide on the conversation's page, or with `bree approvals`\n"

        nil ->
          ""
      end

    page =
      case conversation_url(thread.conversation_id) do
        nil -> ""
        url -> " · [Conversation page](#{url})"
      end

    "**Task: #{one_line(task.title)}** · #{status}\n#{where}#{pr}\n" <>
      wait <> "Follow it with `bree tasks show #{task.id}`#{page}"
  end

  # What a working task waits for before its agent works, or on a person.
  defp waiting(%{status: "working"} = task) do
    build = task.build_id && Builds.get(task.org_id, task.build_id)

    approvals =
      Repo.aggregate(
        from(a in Approval, where: a.task_id == ^task.id and a.status == "pending"),
        :count
      )

    cond do
      approvals > 0 -> {:approval, approvals}
      build && build.status in ["building", "warming"] -> {:building, build}
      match?(%{status: "pending"}, Repo.get(Agents.Agent, task.agent_id)) -> :setting_up
      true -> nil
    end
  end

  defp waiting(_task), do: nil

  defp one_line(text), do: text |> String.replace(~r/\s+/, " ") |> String.trim()

  @doc "The conversation's page on the core's web server, when the core knows its public URL."
  def conversation_url(conversation_id) do
    case public_url() do
      nil -> nil
      url -> url <> "/conversations/" <> conversation_id
    end
  end

  @doc "The core's public URL, without a trailing slash, or nil."
  def public_url do
    case Application.get_env(:bree, :public_url) do
      url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
      _ -> nil
    end
  end

  defp claim_ms, do: config(:claim_ms, 60_000)
  defp card_ms, do: config(:card_ms, 3_000)

  defp config(key, default),
    do: Application.get_env(:bree, __MODULE__, []) |> Keyword.get(key, default)
end
