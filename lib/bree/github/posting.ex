defmodule Bree.GitHub.Posting do
  @moduledoc """
  What Bree posts on an issue or a pull request (ADR 0036), as its app.

  Each mention gets one comment (`kind: "mention"`), created when the front
  agent's run for it ends and edited through its life, at most once every few
  seconds: the latest reply to the mention, then a status block for each
  task the mention started or continued. A task's outcome, relayed back to
  the front agent, replaces the reply; when the reply it replaces is older
  than `ping_after_ms`, a short new comment pings the person who asked,
  since GitHub doesn't notify on edits. A message that never reached the
  agent says why in its mention's comment.

  Every comment is claimed before GitHub is called (`Bree.GitHub.Post`), so
  it's created once, and the caller holds the thread (`Bree.GitHub.Lock`). A
  mention in a review comment is answered in that review thread; anything
  else is a comment on the issue or pull request. Approvals are never
  posted: a task waiting on one says so, with its conversation's page.
  """
  import Ecto.Query
  require Logger

  alias Bree.{Agents, Audit, Builds, Jobs, Repo}
  alias Bree.Accounts.Organization
  alias Bree.Approvals.Approval
  alias Bree.Conversations.Message
  alias Bree.Git.{Connection, Repository}
  alias Bree.GitHub.{Mention, Post, TaskBlock, Text, Threads}
  alias Bree.GitProviders.GitHub.{App, Issues}
  alias Bree.Tasks.Task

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
            where: p.status in ["pending", "empty"]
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

      case say(ctx, review_thread_id, out(ctx, text)) do
        {:ok, comment} ->
          {:ok, save(post, status: "posted", comment_id: comment.id, url: comment.url)}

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
  defp say(ctx, nil, text) do
    with {:ok, id, url} <- Issues.comment(ctx.client, ctx.number, text),
         do: {:ok, %{id: id, url: url, kind: "issue_comment"}}
  end

  defp say(ctx, review_thread_id, text) do
    case Issues.reply(ctx.client, ctx.number, review_thread_id, text) do
      {:ok, id, url} -> {:ok, %{id: id, url: url, kind: "review_comment"}}
      {:error, :not_found} -> say(ctx, nil, text)
      error -> error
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

  ## Delivering

  @doc """
  Brings the post for `{kind, subject}` up to date on GitHub: creates or
  edits a mention's comment, or says a ping, a failure or a reply once.
  `{:error, reason}` asks to be tried again; on the last attempt (`last?`) a
  once-post is given up. `{:snooze, seconds}` when an edit must wait.
  """
  def deliver(%Post{} = post, last?) do
    repo = Repo.get!(Repository, post.repository_id)
    ctx = context(repo, post.number)

    case post.kind do
      "mention" -> sync(ctx, post)
      "ping" -> ping(ctx, post, last?)
      "reply" -> reply(ctx, post, last?)
      "failure" -> failure(ctx, post, last?)
      _ -> :ok
    end
  end

  ## A mention's comment

  @doc """
  Creates the mention's comment once its reply is ready, or edits it when
  its text changed and the last edit was long enough ago (`force` doesn't
  wait).
  """
  def sync(ctx, %Post{kind: "mention"} = post, force \\ false) do
    started = DateTime.utc_now()

    result =
      case post.status do
        s when s in ["pending", "empty"] ->
          create(ctx, post)

        "posting" when is_nil(post.comment_id) ->
          if DateTime.diff(started, post.updated_at, :millisecond) > claim_ms() do
            abandon("mention", post.subject_id, DateTime.add(started, -claim_ms(), :millisecond))
            :ok
          else
            {:snooze, 2}
          end

        "posted" ->
          edit(ctx, post, force)

        _ ->
          :ok
      end

    if result == :ok, do: settle(post, started)
    result
  end

  # Nothing more is owed for what changed before `started`.
  defp settle(post, started) do
    Repo.update_all(
      from(p in Post, where: p.id == ^post.id and p.owed_at <= ^started),
      set: [owed_at: nil]
    )
  end

  defp create(ctx, post) do
    mention = Repo.get!(Mention, post.subject_id)
    ready? = is_binary(post.run_id) or is_binary(post.message_id)
    body = if ready?, do: render(ctx, post), else: ""

    cond do
      not ready? ->
        :ok

      body == "" ->
        save(post, status: "empty")
        eyes_off(ctx, answered(post, mention))
        Logger.info("the front agent's run wrote nothing to post", meta(ctx, post))
        :ok

      true ->
        case claim(ctx, "mention", mention.id) do
          {:ok, claimed} ->
            ctx = client(ctx)

            case say(ctx, mention.review_thread_id, body) do
              {:ok, comment} ->
                now = DateTime.utc_now()

                post =
                  save(claimed,
                    status: "posted",
                    comment_id: comment.id,
                    comment_kind: comment.kind,
                    url: comment.url,
                    digest: digest(body),
                    edited_at: now,
                    replied_at: now
                  )

                eyes_off(ctx, answered(post, mention))
                Threads.owe_pointers(post)
                posted(ctx, post, "github.posted")
                :ok

              {:error, e} ->
                save(claimed, status: "pending")
                {:error, "posting a mention's comment to github failed: #{inspect(e)}"}
            end

          :taken ->
            {:snooze, 2}
        end
    end
  end

  defp edit(ctx, post, force) do
    body = render(ctx, post)
    digest = digest(body)

    wait =
      card_ms() -
        DateTime.diff(DateTime.utc_now(), post.edited_at || post.updated_at, :millisecond)

    cond do
      post.digest == digest ->
        eyes_off(ctx, answered(post, Repo.get!(Mention, post.subject_id)))
        :ok

      wait > 0 and not force ->
        {:snooze, max(1, div(wait + 999, 1000))}

      true ->
        ctx = client(ctx)
        target = {String.to_existing_atom(post.comment_kind), post.comment_id}

        case Issues.edit(ctx.client, target, body) do
          :ok ->
            post = save(post, digest: digest, edited_at: DateTime.utc_now())
            eyes_off(ctx, answered(post, Repo.get!(Mention, post.subject_id)))
            posted(ctx, post, "github.edited")
            :ok

          {:error, :not_found} ->
            Logger.warning(
              "a mention's comment is gone from github; it isn't posted again",
              meta(ctx, post)
            )

            save(post, digest: digest)
            :ok

          {:error, e} ->
            {:error, "editing a mention's comment on github failed: #{inspect(e)}"}
        end
    end
  end

  # The mention, and any other mention its run answered, lose their 👀.
  defp answered(%Post{run_id: nil}, mention), do: [mention]

  defp answered(post, mention),
    do: Enum.uniq_by([mention | mentions_of_run(post.run_id)], & &1.id)

  defp digest(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  defp posted(ctx, post, action) do
    thread = Threads.get(ctx.repo.id, ctx.number)

    Audit.record!(ctx.org.id, action,
      subject: post,
      data: %{
        repository: ctx.repo.path,
        number: ctx.number,
        comment_id: post.comment_id,
        mention_id: post.subject_id,
        run_id: post.run_id,
        message_id: post.message_id
      }
    )

    Logger.info(
      if(action == "github.posted",
        do: "mention's comment posted to github",
        else: "mention's comment edited on github"
      ),
      meta(ctx, post) ++ [conversation_id: thread && thread.conversation_id]
    )

    if action == "github.posted" do
      run = post.run_id && Repo.get(Agents.Run, post.run_id)

      Bree.Activity.publish(ctx.org.id, "github.reply", %{
        agent_id: run && run.agent_id,
        run_id: post.run_id,
        conversation_id: thread && thread.conversation_id,
        repository: ctx.repo.path,
        number: ctx.number
      })
    end
  end

  defp meta(ctx, post),
    do: [
      org_id: ctx.org.id,
      repository: ctx.repo.path,
      number: ctx.number,
      github_post: post.id,
      github_mention: post.subject_id,
      run_id: post.run_id
    ]

  @doc """
  The mention's comment: its reply, then its tasks' status blocks. The reply
  is cut first, so the blocks stay whole within GitHub's limit.
  """
  def render(ctx, %Post{} = post) do
    thread = Threads.get(ctx.repo.id, ctx.number)
    compose(reply_of(ctx, post), blocks(post, thread), ctx.slug)
  end

  @separator "\n\n---\n\n"

  @doc false
  def compose(reply, blocks, slug) do
    reply = reply && Text.neutralize(reply, slug)
    blocks = blocks |> Enum.map(&Text.neutralize(&1, slug)) |> Enum.join("\n\n")
    budget = Text.limit() - String.length(blocks) - String.length(@separator)

    case {reply, blocks} do
      {nil, ""} -> ""
      {nil, blocks} -> Text.cut(blocks, Text.limit())
      {reply, ""} -> Text.cut(reply, Text.limit())
      {reply, blocks} when budget < 200 -> Text.cut(reply <> @separator <> blocks, Text.limit())
      {reply, blocks} -> Text.cut(reply, budget) <> @separator <> blocks
    end
  end

  defp reply_of(ctx, %Post{message_id: id}) when is_binary(id),
    do: failure_text(ctx, Repo.get!(Message, id))

  defp reply_of(_ctx, %Post{run_id: id}) when is_binary(id),
    do: reply_text(Repo.get!(Agents.Run, id))

  defp reply_of(_ctx, _post), do: nil

  defp blocks(post, thread) do
    Repo.all(
      from b in TaskBlock,
        join: t in Task,
        on: t.id == b.task_id,
        where: b.post_id == ^post.id,
        order_by: [b.inserted_at, b.id],
        select: {b, t}
    )
    |> Enum.map(fn
      {%TaskBlock{moved_to_id: nil}, task} ->
        task_text(task, Repo.get!(Repository, task.repository_id), thread)

      {%TaskBlock{moved_to_id: later}, task} ->
        where =
          case Repo.get(Post, later) do
            %Post{url: url} when is_binary(url) -> "[a later comment](#{url})"
            _ -> "a later comment"
          end

        "**Task: #{one_line(task.title)}** · continued in #{where}"
    end)
  end

  ## Pings

  # The mention's comment is brought up to date first, so the ping points at what changed.
  defp ping(ctx, post, last?) do
    parent = Repo.get!(Post, post.parent_id)

    case sync(ctx, parent, true) do
      {:snooze, s} ->
        {:snooze, s}

      _ ->
        parent = Repo.reload!(parent)
        mention = Repo.get!(Mention, parent.subject_id)
        run = Repo.get!(Agents.Run, post.subject_id)
        place = if parent.comment_kind == "review_comment", do: mention.review_thread_id

        with {:ok, post} <- claim(ctx, "ping", run.id) do
          ctx = client(ctx)

          case say(ctx, place, out(ctx, ping_text(mention, parent, run))) do
            {:ok, comment} ->
              post = save(post, status: "posted", comment_id: comment.id, url: comment.url)

              Audit.record!(ctx.org.id, "github.pinged",
                subject: post,
                data: %{
                  repository: ctx.repo.path,
                  number: ctx.number,
                  comment_id: post.comment_id,
                  login: mention.author_login,
                  run_id: run.id
                }
              )

              Logger.info("pinged #{mention.author_login} on github", meta(ctx, parent))
              :ok

            {:error, e} ->
              retry(post, last?, "posting a ping to github failed: #{inspect(e)}", run_id: run.id)
          end
        else
          :taken -> :ok
        end
    end
  end

  @doc false
  def ping_text(mention, parent, run) do
    tasks = Threads.relayed_tasks(run.id)

    what =
      case tasks do
        [task] -> "the task \"#{one_line(task.title)}\" #{outcome(task)}#{summary(task, run)}."
        tasks -> "#{length(tasks)} tasks reported back."
      end

    details =
      case parent.url do
        nil -> ""
        url -> " Details are in my comment: #{url}"
      end

    "@#{mention.author_login} #{what}#{details}"
  end

  defp outcome(%{status: "idle"}), do: "finished"
  defp outcome(%{status: "failed"}), do: "failed"
  defp outcome(%{status: "cancelled"}), do: "was closed"
  defp outcome(%{status: "expired"}), do: "expired"
  defp outcome(_task), do: "reported back"

  defp summary(%{pull_request: n}, _run) when is_integer(n), do: ", with pull request ##{n}"

  defp summary(_task, run) do
    case first_sentence(reply_text(run)) do
      nil -> ""
      sentence -> ": " <> sentence
    end
  end

  defp first_sentence(nil), do: nil

  defp first_sentence(text) do
    line =
      text
      |> String.split("\n", trim: true)
      |> Enum.map(&(&1 |> String.trim_leading("#") |> String.trim()))
      |> Enum.find(&(&1 != "" and not String.starts_with?(&1, "```")))

    case line && Regex.run(~r/^.+?[.!?](?=\s|$)/u, line) do
      nil when is_binary(line) -> line |> String.slice(0, 200) |> String.trim_trailing(".")
      nil -> nil
      [sentence] -> sentence |> String.slice(0, 200) |> String.trim_trailing(".")
    end
  end

  ## Once-posts: replies and failures no mention owns

  defp reply(ctx, post, last?) do
    run = Repo.get!(Agents.Run, post.subject_id)

    if run.status == "running" do
      :ok
    else
      with {:ok, post} <- claim(ctx, "reply", run.id) do
        case reply_text(run) do
          nil ->
            save(post, status: "empty")
            :ok

          text ->
            case say(client(ctx), nil, out(ctx, text)) do
              {:ok, comment} ->
                save(post, status: "posted", comment_id: comment.id, url: comment.url)
                Logger.info("reply posted to github", org_id: ctx.org.id, run_id: run.id)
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

  @doc "What the front agent's run said, or that it failed; nil when it said nothing."
  def reply_text(run) do
    case Agents.run_text(run.id) do
      "" when run.status == "failed" ->
        "Something went wrong on my side, so I couldn't finish that. (Run `#{run.id}`.)"

      "" ->
        nil

      final ->
        final
    end
  end

  # The mention's comment says why, when a mention owns the message; else a comment of its own.
  defp failure(ctx, post, last?) do
    message = Repo.get!(Message, post.subject_id)
    mentions = Repo.all(from m in Mention, where: m.message_id == ^message.id)

    with {:ok, post} <- claim(ctx, "failure", message.id) do
      eyes_off(ctx, mentions)
      for m <- mentions, do: react(ctx, m, "confused")
      thread = Threads.get(ctx.repo.id, ctx.number)

      case thread && Threads.mention_for_message(thread, message) do
        %Mention{} = mention ->
          mention_post = Threads.attach_failure(thread, mention, message)
          save(post, status: "folded", parent_id: mention_post.id)

          case sync(ctx, Repo.reload!(mention_post)) do
            :ok -> :ok
            _ -> Jobs.enqueue(Bree.Jobs.GitHubPost.for(ctx.org.id, "mention", mention.id))
          end

          :ok

        nil ->
          case say(client(ctx), nil, out(ctx, failure_text(ctx, message))) do
            {:ok, comment} ->
              save(post, status: "posted", comment_id: comment.id, url: comment.url)
              :ok

            {:error, e} ->
              retry(post, last?, "posting a failure to github failed: #{inspect(e)}",
                message_id: message.id
              )
          end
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

  ## Task status blocks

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

  @doc "How long, at least, between two edits of a comment."
  def card_ms, do: config(:card_ms, 3_000)

  @doc "How old a reply may be when a task's outcome replaces it, before the person is pinged."
  def ping_after_ms, do: config(:ping_after_ms, 120_000)

  defp config(key, default),
    do: Application.get_env(:bree, __MODULE__, []) |> Keyword.get(key, default)
end
