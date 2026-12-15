defmodule Bree.Tasks do
  @moduledoc """
  Work in a repository, done by a task agent in its own workspace (ADR 0008,
  0019, 0020). A front agent starts tasks for its conversation, and people and
  their own agents start them directly. Anyone who can see a task can follow
  and steer it; every message is attributed to its sender, and when the task
  agent's run ends, its outcome goes to each conversation waiting on it.
  A task that's done expires by itself, and its sandbox is deleted (ADR 0032).
  """

  import Ecto.Query
  require Logger
  alias Bree.{Agents, Audit, Builds, Git, Jobs, Repo}
  alias Bree.Git.Repository
  alias Bree.Accounts.Principal
  alias Bree.Agents.{Agent, Run}
  alias Bree.Conversations.Message
  alias Bree.Jobs.Relay
  alias Bree.Tasks.Task

  @relay_text_limit 4_000

  @doc """
  Starts a task for `principal`. Options: `conversation_id`, the conversation
  it's started from (none when started directly), and `agent`, the front agent
  starting it. Every task works in one of the organization's repositories:

    * `repository` names it (`owner/name`);
    * `base` is the branch to start from, or `pull_request` a pull request
      whose branch to work on; the default branch when neither is given;
    * `environment` names one the repository's `.bree/` defines, needed only
      when it defines several. A repository that defines none gets the generic
      environment.

  The principal must be able to read the repository. When open tasks could
  continue the work (`continuable/5`), the task isn't started and they're
  returned as `{:error, {:existing, tasks}}`, unless `new` is true.
  """
  def start(%Principal{} = principal, attrs, opts \\ []) do
    changeset = Task.changeset(%Task{}, attrs)
    org = Repo.get!(Bree.Accounts.Organization, principal.org_id)
    origin = opts[:conversation_id]

    with true <- changeset.valid? || {:error, changeset},
         {:ok, repo} <- repository(org.id, attrs[:repository]),
         :ok <- Git.check_active(repo),
         :ok <- Git.check_readable(repo, principal),
         {:ok, base} <- base(repo, principal, attrs),
         :ok <- no_existing(org.id, principal, origin, repo, base, attrs[:new] == true),
         {:ok, fetched} <- fetch(repo, base.branch),
         {:ok, env} <- Builds.pick_environment(fetched.environments, blank(attrs[:environment])) do
      build = env && Builds.for_task(org, principal, repo, env, fetched)
      create(org, principal, origin, opts, changeset, repo, base, env, build, fetched)
    end
  end

  defp create(org, principal, origin, opts, changeset, repo, base, env, build, fetched) do
    front = opts[:agent]

    {:ok, task} =
      Repo.transact(fn ->
        agent = Agents.create_agent!(org, nil, "task")

        task =
          changeset
          |> Ecto.Changeset.change(
            org_id: org.id,
            conversation_id: origin,
            agent_id: agent.id,
            repository_id: repo.id,
            environment: env,
            build_id: build && build.id,
            ref: fetched.ref,
            commit: fetched.commit,
            branch: base.branch,
            pull_request: base.pull_request,
            pull_request_url: base.pull_request_url,
            requested_by_id: principal.id,
            status: "working",
            last_active_at: Bree.Clock.now()
          )
          |> Repo.insert!()

        # An extension's task is its own from the start (ADR 0030).
        if o = opts[:extension_origin] do
          Bree.Extensions.Actions.Origins.insert(
            Map.merge(o, %{org_id: org.id, kind: "task", ref: task.id})
          )

          if o[:call],
            do:
              Bree.Extensions.Actions.Origins.insert(
                Map.merge(o, %{
                  org_id: org.id,
                  kind: "task_call",
                  ref: o.call <> "=" <> task.id,
                  tools: []
                })
              )
        end

        {:ok, task}
      end)

    Audit.record!(org.id, "task.started",
      principal_id: principal.id,
      agent_id: front && front.id,
      subject: task,
      data: %{
        title: task.title,
        repository: repo.path,
        environment: env,
        ref: task.ref,
        commit: task.commit,
        build_id: task.build_id
      }
    )

    Bree.Activity.publish(org.id, "task.started", %{
      task_id: task.id,
      agent_id: task.agent_id,
      title: task.title,
      repository: repo.path,
      environment: env,
      build_id: task.build_id,
      conversation_id: origin,
      front_agent_id: front && front.id
    })

    source =
      cond do
        front -> "front_agent"
        principal.kind == "extension" -> "extension"
        true -> "human"
      end

    {:ok, _} =
      Agents.send_message(agent!(task), principal, task.intent, source, conversation: origin)

    if front, do: Bree.Surfaces.task_delegated(task, origin)
    Bree.Surfaces.task_changed(task)
    Bree.Events.Tasks.emit(task, "task.started")
    {:ok, task}
  end

  defp blank(value) when value in [nil, ""], do: nil
  defp blank(value), do: value

  defp repository(org_id, path) when is_binary(path) and path != "" do
    case Git.get_repository(org_id, path) do
      {:ok, repo} ->
        {:ok, repo}

      {:error, :ambiguous} ->
        {:error, "#{path} matches repositories at several hosts; name it as host/owner/name"}

      {:error, _} ->
        {:error, "the organization has no repository #{path}; #{known_repositories(org_id)}"}
    end
  end

  defp repository(org_id, _path),
    do: {:error, "name the repository to work in; #{known_repositories(org_id)}"}

  defp known_repositories(org_id) do
    case Git.list_repositories(org_id) do
      [] -> "it has none yet, and an owner can add one: bree git repos add <owner/name>"
      repos -> "it has: " <> Enum.map_join(repos, ", ", & &1.path)
    end
  end

  # The branch a task starts on: a pull request's, the one named, or nil for the default branch.
  defp base(repo, principal, %{pull_request: number}) when is_integer(number) do
    with {:ok, pr} <- Git.pull_request(repo, principal, number) do
      if pr.same_repository,
        do: {:ok, %{branch: pr.head, pull_request: pr.number, pull_request_url: pr.url}},
        else:
          {:error,
           "pull request ##{number} comes from a fork; Bree works only on branches of #{repo.path}"}
    end
  end

  defp base(repo, _principal, attrs) do
    branch =
      case blank(attrs[:base]) do
        nil -> nil
        "refs/heads/" <> branch -> branch
        branch -> branch
      end

    {:ok,
     %{
       branch: if(branch == repo.default_branch, do: nil, else: branch),
       pull_request: nil,
       pull_request_url: nil
     }}
  end

  defp no_existing(_org_id, _principal, _origin, _repo, _base, true), do: :ok

  defp no_existing(org_id, principal, origin, repo, base, false) do
    case continuable(org_id, principal, origin, repo, base.branch) do
      [] -> :ok
      tasks -> {:error, {:existing, tasks}}
    end
  end

  @doc """
  The open tasks `principal` can see that a new task in `repo` on `branch`
  (nil for the default branch) could continue instead: those `conversation_id`
  started in the repository, and those working on the branch.
  """
  def continuable(_org_id, _principal, nil, _repo, nil), do: []

  def continuable(org_id, principal, conversation_id, repo, branch) do
    filters = %{repository_id: repo.id, open: true, continues: {conversation_id, branch}}
    visible(org_id, principal, conversation_id, filters)
  end

  defp fetch(repo, branch) do
    case Git.fetch(repo, branch) do
      {:ok, fetched} -> {:ok, fetched}
      {:error, %{message: message}} -> {:error, "couldn't fetch #{repo.path}: #{message}"}
      {:error, message} when is_binary(message) -> {:error, message}
      {:error, reason} -> {:error, "couldn't fetch #{repo.path}: #{inspect(reason)}"}
    end
  end

  @doc """
  The tasks `principal` can see, newest activity first: those of
  `conversation_id`, and those in repositories they can read. Filters:
  `repository_id`, `branch`, `pull_request`, `status`, and `open` (not
  cancelled or expired).
  """
  def visible(org_id, principal, conversation_id, filters \\ %{}) do
    query =
      Enum.reduce(filters, from(t in Task, where: t.org_id == ^org_id), fn
        {:repository_id, id}, q -> where(q, [t], t.repository_id == ^id)
        {:branch, branch}, q -> where(q, [t], t.branch == ^branch)
        {:pull_request, number}, q -> where(q, [t], t.pull_request == ^number)
        {:status, status}, q -> where(q, [t], t.status == ^status)
        {:open, true}, q -> where(q, [t], t.status not in ^Task.ended())
        {:continues, {conv, branch}}, q -> where(q, ^continues(conv, branch))
        _, q -> q
      end)

    tasks = Repo.all(from t in query, order_by: [desc: t.updated_at], limit: 50)
    repos = Repo.all(from r in Repository, where: r.id in ^Enum.map(tasks, & &1.repository_id))

    readable =
      for repo <- repos,
          Git.check_readable(repo, principal) == :ok,
          into: MapSet.new(),
          do: repo.id

    Enum.filter(
      tasks,
      &(from_conversation?(&1, conversation_id) or MapSet.member?(readable, &1.repository_id))
    )
  end

  defp continues(nil, branch), do: dynamic([t], t.branch == ^branch)
  defp continues(conversation_id, nil), do: dynamic([t], t.conversation_id == ^conversation_id)

  defp continues(conversation_id, branch),
    do: dynamic([t], t.conversation_id == ^conversation_id or t.branch == ^branch)

  @doc "Filters for `visible/4` from request parameters: `repository` (a path), `branch`, `pull_request`, `status`, `open`."
  def filters(org_id, params) do
    base =
      %{
        branch: params["branch"],
        pull_request: params["pull_request"],
        status: params["status"],
        open: params["open"] in [true, "true"] || nil
      }
      |> Map.reject(fn {_, v} -> v in [nil, ""] end)

    case params["repository"] do
      path when is_binary(path) and path != "" ->
        case Git.get_repository(org_id, path) do
          {:ok, repo} -> {:ok, Map.put(base, :repository_id, repo.id)}
          {:error, _} -> {:error, "the organization has no repository #{path}"}
        end

      _ ->
        {:ok, base}
    end
  end

  @doc "Whether `principal` can see the task, from `conversation_id` (or none)."
  def visible?(%Task{} = task, principal, conversation_id \\ nil) do
    from_conversation?(task, conversation_id) or
      Git.check_readable(Repo.get!(Repository, task.repository_id), principal) == :ok
  end

  defp from_conversation?(_task, nil), do: false
  defp from_conversation?(task, conversation_id), do: task.conversation_id == conversation_id

  @doc "What an agent needs to decide whether to continue a task: where it works and how it stands."
  def summary(%Task{} = task, conversation_id) do
    repo = Repo.get!(Repository, task.repository_id)
    requester = Repo.get(Principal, task.requested_by_id)

    %{
      task_id: task.id,
      title: task.title,
      status: task.status,
      repository: repo.path,
      environment: task.environment,
      branch: task.branch,
      pull_request: task.pull_request && %{number: task.pull_request, url: task.pull_request_url},
      requested_by: requester && requester.name,
      in_this_conversation: from_conversation?(task, conversation_id),
      started_at: task.inserted_at,
      last_activity_at: task.last_active_at,
      expired: expired_view(task),
      latest_result: task.result && tail(task.result, 1_000)
    }
  end

  @doc "Records the pull request a task opened for its branch."
  def pull_request_opened(%Task{} = task, %{number: number, url: url}, head) do
    task =
      task
      |> Ecto.Changeset.change(branch: head, pull_request: number, pull_request_url: url)
      |> Repo.update!()

    Bree.Surfaces.task_changed(task)
    Bree.Events.Tasks.emit(task, "task.pull_request_opened", %{"number" => number, "url" => url})
    task
  end

  @doc """
  A pull request of `repo` changed state at the provider (`"open"`,
  `"closed"` or `"merged"`). Its open tasks remember when it closed, and
  forget it when it's reopened (ADR 0032).
  """
  def pull_request_changed(%Repository{} = repo, number, state, %DateTime{} = at)
      when state in ["open", "closed", "merged"] do
    tasks =
      Repo.all(
        from t in Task,
          where:
            t.org_id == ^repo.org_id and t.repository_id == ^repo.id and
              t.pull_request == ^number and t.status not in ^Task.ended()
      )

    for task <- tasks do
      closed_at =
        case state do
          "open" -> nil
          _ -> task.pull_request_closed_at || at
        end

      if closed_at != task.pull_request_closed_at do
        task |> Ecto.Changeset.change(pull_request_closed_at: closed_at) |> Repo.update!()

        Logger.info("pull request ##{number} is #{state}; the task's expiry follows",
          org_id: task.org_id,
          task_id: task.id,
          repository: repo.path,
          pull_request: number
        )
      end
    end

    :ok
  end

  @doc """
  Ends a task by itself (ADR 0032), for `reason` (`"pull_request_closed"` or
  `"inactive"`), if it's still due when its row is locked: not working, its
  agent with nothing in flight, nothing reopened or touched it since. The
  deletion of its sandbox is enqueued with it.
  """
  def expire(%Task{} = task, reason, now \\ Bree.Clock.now())
      when reason in ["pull_request_closed", "inactive"] do
    periods = settings_in_effect(task.org_id)

    Repo.transact(fn ->
      task = lock(task)

      cond do
        task.status not in ["idle", "failed"] ->
          {:ok, :not_due}

        due_reason(task, periods, now) != reason ->
          {:ok, :not_due}

        Agents.busy?(task.agent_id) ->
          {:ok, :busy}

        true ->
          bree = Repo.get_by!(Principal, org_id: task.org_id, kind: "bree")
          last_active_at = task.last_active_at

          task = set_status(task, "expired", expired_at: now, expired_reason: reason)

          Audit.record!(task.org_id, "task.expired",
            principal_id: bree.id,
            agent_id: task.agent_id,
            subject: task,
            data: %{
              reason: reason,
              pull_request: task.pull_request,
              pull_request_closed_at: task.pull_request_closed_at,
              last_active_at: last_active_at,
              periods: periods
            }
          )

          Jobs.enqueue(Bree.Jobs.DeleteSandbox.for(task))
          Bree.Network.Requests.task_ended(task)

          Logger.info("task expired: #{reason}",
            org_id: task.org_id,
            task_id: task.id,
            agent_id: task.agent_id,
            expired_reason: reason
          )

          {:ok, {:expired, task}}
      end
    end)
  end

  @doc """
  Why the task is due to expire at `now`, or nil: a pull request closed
  longer ago than its period, with no activity since, or no activity for
  longer than the inactive period.
  """
  def due_reason(%Task{} = task, periods, now) do
    closed_cutoff = DateTime.add(now, -periods.pull_request_closed_hours * 3600)
    inactive_cutoff = DateTime.add(now, -periods.inactive_hours * 3600)

    cond do
      task.pull_request_closed_at &&
        DateTime.compare(task.pull_request_closed_at, closed_cutoff) != :gt &&
          DateTime.compare(task.last_active_at, closed_cutoff) != :gt ->
        "pull_request_closed"

      DateTime.compare(task.last_active_at, inactive_cutoff) != :gt ->
        "inactive"

      true ->
        nil
    end
  end

  @doc "When the organization's tasks end by themselves (ADR 0032), its defaults when unset."
  def settings(org_id) do
    Repo.with_org(org_id, fn -> Repo.get(Bree.Tasks.Settings, org_id) end) ||
      %Bree.Tasks.Settings{org_id: org_id}
  end

  @doc "The periods in effect for the organization's tasks, in hours."
  def settings_in_effect(org_id), do: org_id |> settings() |> Bree.Tasks.Settings.effective()

  @doc "Changes when the organization's tasks end by themselves, for an owner."
  def put_settings(%Bree.Scope{org: org, principal: %{role: "owner"} = principal}, attrs) do
    Repo.with_org(org.id, fn ->
      changeset = Bree.Tasks.Settings.changeset(settings(org.id), attrs)

      save =
        if Ecto.get_meta(changeset.data, :state) == :loaded,
          do: &Repo.update/1,
          else: &Repo.insert/1

      with {:ok, saved} <- save.(changeset) do
        Audit.record!(org.id, "task.settings_changed",
          principal_id: principal.id,
          data: Map.take(saved, [:pull_request_closed_hours, :inactive_hours])
        )

        Logger.info("task settings changed", org_id: org.id, principal_id: principal.id)
        {:ok, saved}
      end
    end)
  end

  def put_settings(_scope, _attrs), do: {:error, :not_an_owner}

  def get(org_id, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Task{} = task <- Repo.get_by(Task, id: id, org_id: org_id) do
      {:ok, task}
    else
      _ -> {:error, :not_found}
    end
  end

  def list(conversation_id),
    do:
      Repo.all(
        from t in Task, where: t.conversation_id == ^conversation_id, order_by: t.inserted_at
      )

  def agent!(%Task{agent_id: id}), do: Repo.get!(Agent, id)

  @doc "The task's first message: its instructions."
  def first_message(%Task{agent_id: id}),
    do:
      Repo.one!(
        from m in Message, where: m.agent_id == ^id, order_by: [asc: m.inserted_at], limit: 1
      )

  @doc """
  A message for the task agent, from a person steering directly or from a
  front agent. It reaches the agent at once, steering the work in progress if
  there is any; a suspended agent resumes with its session. The run's outcome
  goes to `conversation_id`, the conversation it was said in, if any.
  """
  def message(task, principal, body, source, conversation_id \\ nil, key \\ nil)

  # The task's row is locked, so a message and the task's expiry never cross.
  def message(%Task{} = task, %Principal{} = principal, body, source, conversation_id, key)
      when source in ["human", "front_agent", "extension"] do
    Repo.transact(fn ->
      case lock(task) do
        %Task{status: "cancelled"} ->
          {:error, :cancelled}

        %Task{status: "expired"} = task ->
          {:error, {:expired, task}}

        task ->
          with {:ok, message} <-
                 Agents.send_message(agent!(task), principal, body, source,
                   conversation: conversation_id,
                   key: key
                 ) do
            if source == "front_agent", do: Bree.Surfaces.task_delegated(task, conversation_id)
            set_status(task, "working")
            {:ok, message}
          end
      end
    end)
  end

  defp lock(%Task{id: id}), do: Repo.one!(from t in Task, where: t.id == ^id, lock: "FOR UPDATE")

  @doc """
  Why an expired task can't take a message, and how to carry on its work: a
  new task on its branch.
  """
  def expired_notice(%Task{status: "expired"} = task) do
    repo = Repo.get!(Repository, task.repository_id)

    why =
      case task.expired_reason do
        "pull_request_closed" ->
          "its pull request ##{task.pull_request} was merged or closed"

        "inactive" ->
          "nothing happened in it for #{hours_text(settings_in_effect(task.org_id).inactive_hours)}"
      end

    where =
      if task.branch,
        do: "on branch #{task.branch} of #{repo.path}",
        else: "on the default branch of #{repo.path}"

    "Task \"#{task.title}\" (#{task.id}) expired on #{Calendar.strftime(task.expired_at, "%Y-%m-%d")} " <>
      "because #{why}. Its sandbox was deleted, so it can't continue; its history is kept. " <>
      "To carry on its work, start a new task #{where}."
  end

  defp hours_text(hours) when rem(hours, 24) == 0 and hours >= 48, do: "#{div(hours, 24)} days"
  defp hours_text(24), do: "a day"
  defp hours_text(1), do: "an hour"
  defp hours_text(hours), do: "#{hours} hours"

  defp expired_view(%Task{status: "expired"} = task),
    do: %{at: task.expired_at, reason: task.expired_reason}

  defp expired_view(_task), do: nil

  @doc "Stops the task's work in progress. The task stays open for more messages."
  def stop(%Task{status: "expired"} = task, _principal), do: {:ok, task}

  def stop(%Task{} = task, %Principal{} = principal) do
    Audit.record!(task.org_id, "task.stopped", principal_id: principal.id, subject: task)

    case Agents.stop(agent!(task), principal) do
      :ok -> {:ok, task}
      {:error, message} -> {:error, message}
    end
  end

  @doc "Stops the task's work and closes it. An expired task is closed already."
  def cancel(%Task{status: "expired"} = task, _principal), do: {:ok, task}

  def cancel(%Task{} = task, %Principal{} = principal) do
    _ = Agents.stop(agent!(task), principal)
    Audit.record!(task.org_id, "task.cancelled", principal_id: principal.id, subject: task)
    task = set_status(task, "cancelled")
    Bree.Network.Requests.task_ended(task)
    {:ok, task}
  end

  @doc """
  Where a task stands: its status, the task agent's latest output, its recent
  runs, and its recent messages with who sent them, where from, whether they
  reached the agent and which run took them in. `last_seq` is the agent's
  latest event, for following it from now.
  """
  def status(%Task{} = task) do
    agent = agent!(task)
    last = Agents.latest_run(agent.id)

    %{
      id: task.id,
      title: task.title,
      status: task.status,
      repository: Repo.get!(Repository, task.repository_id).path,
      environment: task.environment,
      branch: task.branch,
      pull_request: task.pull_request && %{number: task.pull_request, url: task.pull_request_url},
      expired: expired_view(task),
      sandbox: agent.status,
      build: (b = task.build_id && Builds.get(task.org_id, task.build_id)) && build_summary(b),
      moving: agent.pending_move && agent.pending_move["build_id"],
      runs: Agents.runs_count(agent.id),
      current_run: last && Map.take(last, [:id, :status, :stop_reason, :error]),
      pending_messages: Agents.pending_count(agent.id),
      last_seq: agent.event_cursor,
      latest_output: last && last.id |> Agents.run_text() |> tail(@relay_text_limit),
      recent_runs:
        for(
          r <- Agents.recent_runs(agent.id, 5),
          do: Map.take(r, [:id, :status, :stop_reason, :error, :started_at, :ended_at])
        ),
      messages: for(m <- Agents.recent_messages(agent.id, 10), do: message_summary(m))
    }
  end

  defp message_summary({message, sender}) do
    %{
      id: message.id,
      from: sender,
      source: message.source,
      via: if(message.conversation_id, do: "conversation", else: "direct"),
      conversation_id: message.conversation_id,
      status: message.status,
      run_id: message.run_id,
      error: message.error,
      body: tail(message.body, 300),
      sent_at: message.inserted_at
    }
  end

  @doc "A readable digest of the task agent's events after `after_seq`, for following it live."
  def progress(%Task{} = task, after_seq \\ 0) do
    events = Agents.list_events(task.agent_id, after_seq, 1_000)

    %{
      cursor: events |> List.last() |> then(&((&1 && &1.seq) || after_seq)),
      lines: events |> Enum.map(&describe(&1.payload)) |> Enum.reject(&is_nil/1) |> merge_text()
    }
  end

  @doc """
  The last `count` lines of an agent's activity, in the words of `progress/2`:
  what it said, the tools it used and the messages it took in.
  """
  def recent_lines(agent_id, count) do
    Repo.all(
      from e in Bree.Agents.Event,
        where: e.agent_id == ^agent_id,
        order_by: [desc: e.seq],
        limit: 300
    )
    |> Enum.reverse()
    |> Enum.map(&describe(&1.payload))
    |> Enum.reject(&is_nil/1)
    |> merge_text()
    |> Enum.take(-count)
    |> Enum.map(&tail(&1, 400))
  end

  defp describe(%{"type" => "acp", "message" => message} = event) do
    case {message, Agents.update_of(event)} do
      {_, %{"sessionUpdate" => "agent_message_chunk", "content" => %{"text" => t}}} ->
        {:text, t}

      {_, %{"sessionUpdate" => "tool_call_update", "title" => title}} when is_binary(title) ->
        "tool: " <> title

      {_, %{"sessionUpdate" => "plan_update", "items" => items}} when is_list(items) ->
        "plan: " <> Enum.map_join(items, "; ", &(&1["content"] || ""))

      {_, %{"sessionUpdate" => "state_update", "state" => "idle", "stopReason" => r}}
      when is_binary(r) ->
        "stopped: " <> r

      {_, %{"sessionUpdate" => "state_update", "state" => "running"}} ->
        "working"

      {%{"method" => "session/prompt", "params" => %{"prompt" => prompt}}, _} ->
        "message: " <> (prompt |> Enum.map_join(&(&1["text"] || "")) |> tail(500))

      {%{"method" => "session/request_permission", "params" => %{"title" => title}}, _} ->
        "asks: " <> title

      _ ->
        nil
    end
  end

  defp describe(%{"type" => "harness_started", "resumed" => true}), do: "resumed"
  defp describe(%{"type" => "harness_exited"}), do: "the harness exited"
  defp describe(_), do: nil

  defp merge_text(items) do
    items
    |> Enum.chunk_by(&match?({:text, _}, &1))
    |> Enum.flat_map(fn
      [{:text, _} | _] = texts -> ["says: " <> Enum.map_join(texts, fn {:text, t} -> t end)]
      lines -> lines
    end)
  end

  defp interrupted(task, run) do
    by =
      Repo.one(
        from e in Audit.Event,
          join: p in Principal,
          on: p.id == e.principal_id,
          where:
            e.subject_id == ^task.id and e.action in ["task.stopped", "task.cancelled"] and
              e.inserted_at >= ^run.started_at,
          order_by: [desc: e.inserted_at],
          limit: 1,
          select: {e.action, p.name}
      )

    case by do
      {"task.cancelled", name} -> "was cancelled by #{name} before it finished"
      {"task.stopped", name} -> "was stopped by #{name} before it finished; it stays open"
      nil -> "was interrupted before it finished"
    end
  end

  @doc false
  def run_ended(%Agent{kind: "task"} = agent, %Run{} = run) do
    task = Repo.get_by!(Task, agent_id: agent.id)

    if run.status == "completed" and waiting?(task, agent) do
      Logger.info("the task waits for its build or move; the core resumes it", task_id: task.id)
    else
      report(task, run)
    end
  end

  def run_ended(_agent, _run), do: :ok

  # A run that ends to wait for the core: it resumes the agent when the build is done or the move made.
  defp waiting?(task, agent) do
    Repo.get!(Agent, agent.id).pending_move != nil or
      Repo.exists?(
        from b in Bree.Builds.Build,
          where: b.task_id == ^task.id and b.status in ["building", "warming"]
      )
  end

  defp report(task, run) do
    output = run.id |> Agents.run_text() |> tail(@relay_text_limit)

    task =
      if task.status in Task.ended(),
        do: task,
        else:
          set_status(task, if(run.status == "failed", do: "failed", else: "idle"), result: output)

    Jobs.enqueue(Relay.for_run(task, run))
    :ok
  end

  @doc false
  def relay_run(%Task{} = task, %Run{} = run) do
    output = run.id |> Agents.run_text() |> tail(@relay_text_limit)

    outcome =
      case run.status do
        "failed" -> "failed: #{run.error}"
        "cancelled" -> interrupted(task, run)
        status -> "#{status} (#{run.stop_reason})"
      end

    relay(task, Agents.run_messages(run.id), "run-ended:" <> run.id, """
    Task "#{task.title}" (#{task.id}) #{outcome}. Status: #{task.status}.

    #{steered(Agents.run_messages(run.id))}The task agent's last output:
    #{if output == "", do: "(none)", else: output}
    """)
  end

  @doc "Records the build a task's agent moved into (ADR 0022)."
  def moved(%Agent{kind: "task"} = agent, build) do
    Repo.get_by!(Task, agent_id: agent.id)
    |> Ecto.Changeset.change(build_id: build.id, environment: build.environment)
    |> Repo.update!()
  end

  @doc """
  What a task's workspace was built from, what its branch defines now, and
  the builds the task asked for (ADR 0022). With `branch: true` it fetches the
  branch to compare digests.
  """
  def environment(%Task{} = task, opts \\ []) do
    build = task.build_id && Builds.get(task.org_id, task.build_id)
    repo = Repo.get!(Repository, task.repository_id)

    %{
      environment: task.environment,
      build: build && build_summary(build),
      branch: if(opts[:branch], do: branch_environments(repo, task, build)),
      requested_builds: for(b <- Builds.for_task_list(task.org_id, task.id), do: build_summary(b))
    }
  end

  defp build_summary(b) do
    %{
      id: b.id,
      environment: b.environment,
      status: b.status,
      source: if(b.task_id && is_nil(b.ref), do: "workspace", else: "branch"),
      ref: b.ref,
      commit: b.commit,
      digest: b.digest,
      error: b.error,
      created_at: b.inserted_at
    }
  end

  defp branch_environments(repo, task, build) do
    branch = task.branch || repo.default_branch

    case fetch(repo, branch) do
      {:ok, fetched} ->
        digest = task.environment && fetched.digests[task.environment]

        %{
          name: branch,
          commit: fetched.commit,
          environments: fetched.environments,
          same_as_workspace:
            cond do
              is_nil(task.environment) -> fetched.environments == []
              is_nil(build) or is_nil(digest) -> nil
              true -> digest == build.digest
            end
        }

      {:error, message} ->
        %{name: branch, error: message}
    end
  end

  @doc false
  # Its workspace is set up: where the task shows its status, it's working.
  def provisioned(%Agent{kind: "task"} = agent) do
    case Repo.get_by(Task, agent_id: agent.id) do
      %Task{} = task -> Bree.Surfaces.task_changed(task)
      nil -> :ok
    end
  end

  @doc false
  def message_failed(%Agent{kind: "task"} = agent, %Message{} = message) do
    task = Repo.get_by!(Task, agent_id: agent.id)
    task = if task.status in Task.ended(), do: task, else: set_status(task, "failed")
    Jobs.enqueue(Relay.for_message(task, message))
    :ok
  end

  def message_failed(_agent, _message), do: :ok

  @doc false
  def relay_failure(%Task{} = task, %Message{} = message) do
    relay(task, [message], "message-failed:" <> message.id, """
    A message to task "#{task.title}" (#{task.id}) didn't reach its agent: #{message.error}
    > #{tail(message.body, 500)}
    """)
  end

  defp steered(messages) do
    messages
    |> Enum.filter(&(&1.source == "human" and is_nil(&1.conversation_id)))
    |> Enum.map_join(fn m ->
      "#{Repo.get!(Principal, m.principal_id).name} messaged the task directly:\n> #{tail(m.body, 1_000)}\n\n"
    end)
  end

  # Each conversation with a message in it hears about it, once per `key`; when none, the task's origin.
  defp relay(task, messages, key, body) do
    targets =
      case messages |> Enum.filter(& &1.conversation_id) |> Enum.group_by(& &1.conversation_id) do
        by when by == %{} and is_nil(task.conversation_id) ->
          []

        by when by == %{} ->
          sender = List.last(messages)
          [{task.conversation_id, (sender && sender.principal_id) || task.requested_by_id}]

        by ->
          for {conversation_id, ms} <- by, do: {conversation_id, List.last(ms).principal_id}
      end

    for {conversation_id, principal_id} <- targets do
      front =
        Repo.one!(
          from a in Agent, where: a.conversation_id == ^conversation_id and a.kind == "front"
        )

      {:ok, _} =
        Agents.send_message(front, Repo.get!(Principal, principal_id), body, "core", key: key)
    end

    :ok
  end

  defp set_status(task, status, changes \\ []) do
    previous = task.status

    task =
      task
      |> Ecto.Changeset.change([status: status, last_active_at: Bree.Clock.now()] ++ changes)
      |> Repo.update!()

    cond do
      status in ["idle", "failed"] and previous == "working" ->
        Bree.Events.Tasks.emit(task, "task.ended", %{"status" => status})

      status in Task.ended() and previous != status ->
        Bree.Events.Tasks.emit(
          task,
          "task.ended",
          Map.reject(%{"status" => status, "reason" => task.expired_reason}, &is_nil(elem(&1, 1)))
        )

      true ->
        :ok
    end

    Bree.Surfaces.task_changed(task)

    Bree.Activity.publish(
      task.org_id,
      "task.status",
      Map.reject(
        %{task_id: task.id, agent_id: task.agent_id, status: status, reason: task.expired_reason},
        &is_nil(elem(&1, 1))
      )
    )

    if task.conversation_id do
      Repo.after_commit(fn ->
        Phoenix.PubSub.broadcast(
          Bree.PubSub,
          "conversation:" <> task.conversation_id,
          {:task, task.id}
        )
      end)
    end

    task
  end

  defp tail(text, limit) when byte_size(text) <= limit, do: text
  defp tail(text, limit), do: "…" <> binary_part(text, byte_size(text) - limit, limit)
end
