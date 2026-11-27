defmodule Bree.Tasks do
  @moduledoc """
  Work a front agent delegates (ADR 0008). Each task has its own task agent and
  workspace. People and the front agent can follow and steer a task; every
  message goes through the task agent's turn coordinator, attributed to its
  principal, and the outcome of every task turn is relayed to the front agent.
  """

  import Ecto.Query
  alias Bree.{Agents, Audit, Builds, Git, Repo}
  alias Bree.Git.Repository
  alias Bree.Accounts.Principal
  alias Bree.Agents.{Agent, Turn}
  alias Bree.Conversations.Message
  alias Bree.Tasks.Task

  @relay_text_limit 4_000

  @doc """
  Starts a task for `principal`, asked for by the front agent of the
  conversation. Every task works in one of the organization's repositories:

    * `repository` names it (`owner/name`);
    * `base` is the branch to start from, or `pull_request` a pull request
      whose branch to work on; the default branch when neither is given;
    * `environment` names one the repository's `.bree/` defines, needed only
      when it defines several. A repository that defines none gets the generic
      environment.

  The principal must be able to read the repository. When tasks they can see
  already work on the branch, the task isn't started and they're returned as
  `{:error, {:existing, tasks}}`, unless `new` is true.
  """
  def start(%Agent{kind: "front"} = front, %Principal{} = principal, attrs) do
    changeset = Task.changeset(%Task{}, attrs)
    org = Repo.get!(Bree.Accounts.Organization, front.org_id)

    with true <- changeset.valid? || {:error, changeset},
         {:ok, repo} <- repository(org.id, attrs[:repository]),
         :ok <- Git.check_readable(repo, principal),
         {:ok, base} <- base(repo, principal, attrs),
         :ok <- no_existing(front, principal, repo, base, attrs[:new] == true),
         {:ok, fetched} <- fetch(repo, base.branch),
         {:ok, env} <- Builds.pick_environment(fetched.environments, blank(attrs[:environment])) do
      build = env && Builds.for_task(org, principal, repo, env, fetched)
      start(org, front, principal, changeset, repo, base, env, build, fetched)
    end
  end

  defp start(org, front, principal, changeset, repo, base, env, build, fetched) do
    {:ok, task} =
      Repo.transact(fn ->
        agent = Agents.create_agent!(org, front.conversation_id, "task")

        task =
          changeset
          |> Ecto.Changeset.change(
            org_id: org.id,
            conversation_id: front.conversation_id,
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
            status: "working"
          )
          |> Repo.insert!()

        {:ok, task}
      end)

    Audit.record!(org.id, "task.started",
      principal_id: principal.id,
      agent_id: front.id,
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

    {:ok, _} = Agents.send_message(agent!(task), principal, task.intent, "front_agent")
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

  defp no_existing(_front, _principal, _repo, %{branch: nil}, _new), do: :ok
  defp no_existing(_front, _principal, _repo, _base, true), do: :ok

  defp no_existing(front, principal, repo, base, false) do
    filters = %{repository_id: repo.id, branch: base.branch, open: true}

    case visible(front.org_id, principal, front.conversation_id, filters) do
      [] -> :ok
      tasks -> {:error, {:existing, tasks}}
    end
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
  cancelled).
  """
  def visible(org_id, principal, conversation_id, filters \\ %{}) do
    query =
      Enum.reduce(filters, from(t in Task, where: t.org_id == ^org_id), fn
        {:repository_id, id}, q -> where(q, [t], t.repository_id == ^id)
        {:branch, branch}, q -> where(q, [t], t.branch == ^branch)
        {:pull_request, number}, q -> where(q, [t], t.pull_request == ^number)
        {:status, status}, q -> where(q, [t], t.status == ^status)
        {:open, true}, q -> where(q, [t], t.status != "cancelled")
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
      &(&1.conversation_id == conversation_id or MapSet.member?(readable, &1.repository_id))
    )
  end

  @doc "Whether `principal` can see the task, from `conversation_id` (or none)."
  def visible?(%Task{} = task, principal, conversation_id \\ nil) do
    task.conversation_id == conversation_id or
      Git.check_readable(Repo.get!(Repository, task.repository_id), principal) == :ok
  end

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
      in_this_conversation: task.conversation_id == conversation_id,
      started_at: task.inserted_at,
      last_activity_at: task.updated_at,
      latest_result: task.result && tail(task.result, 1_000)
    }
  end

  @doc "Records the pull request a task opened for its branch."
  def pull_request_opened(%Task{} = task, %{number: number, url: url}, head) do
    task
    |> Ecto.Changeset.change(branch: head, pull_request: number, pull_request_url: url)
    |> Repo.update!()
  end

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

  @doc """
  A message for the task agent: from a person steering directly, or from a
  front agent. A suspended task agent resumes with its session. The outcome of
  the turn is relayed to `reply_to`'s front agent, or to the task's own
  conversation's.
  """
  def message(task, principal, body, source, reply_to \\ nil)

  def message(%Task{status: "cancelled"}, _principal, _body, _source, _reply_to),
    do: {:error, :cancelled}

  def message(%Task{} = task, %Principal{} = principal, body, source, reply_to)
      when source in ["human", "front_agent"] do
    with {:ok, result} <-
           Agents.send_message(agent!(task), principal, body, source, reply_to: reply_to) do
      set_status(task, "working")
      {:ok, result}
    end
  end

  @doc "Cancels the task's queued and running turns."
  def cancel(%Task{} = task, %Principal{} = principal) do
    agent = agent!(task)

    for %Turn{id: id} <-
          Repo.all(
            from t in Turn, where: t.agent_id == ^agent.id and t.status in ["queued", "running"]
          ) do
      Agents.cancel_turn(agent, principal, id)
    end

    Audit.record!(task.org_id, "task.cancelled", principal_id: principal.id, subject: task)
    {:ok, set_status(task, "cancelled")}
  end

  @doc "Where a task stands: its status, its turns and the task agent's latest output."
  def status(%Task{} = task) do
    agent = agent!(task)
    turns = Repo.all(from t in Turn, where: t.agent_id == ^agent.id, order_by: t.inserted_at)
    last = List.last(turns)

    %{
      id: task.id,
      title: task.title,
      status: task.status,
      repository: Repo.get!(Repository, task.repository_id).path,
      environment: task.environment,
      branch: task.branch,
      pull_request: task.pull_request && %{number: task.pull_request, url: task.pull_request_url},
      sandbox: agent.status,
      turns: length(turns),
      current_turn: last && Map.take(last, [:id, :status, :stop_reason, :error]),
      latest_output: last && last.id |> Agents.turn_text() |> tail(@relay_text_limit)
    }
  end

  @doc "A readable digest of the task agent's events after `after_seq`, for following it live."
  def progress(%Task{} = task, after_seq \\ 0) do
    events = Agents.list_events(task.agent_id, after_seq, 1_000)

    %{
      cursor: events |> List.last() |> then(&((&1 && &1.seq) || after_seq)),
      lines: events |> Enum.map(&describe/1) |> Enum.reject(&is_nil/1) |> merge_text()
    }
  end

  defp describe(%{type: "acp_update", payload: %{"acp" => %{"update" => u}}}) do
    case u do
      %{"sessionUpdate" => "agent_message_chunk", "content" => %{"text" => t}} ->
        {:text, t}

      %{"sessionUpdate" => "tool_call", "title" => title} ->
        "tool: " <> title

      %{"sessionUpdate" => "plan", "entries" => entries} ->
        "plan: " <> Enum.map_join(entries, "; ", & &1["content"])

      _ ->
        nil
    end
  end

  defp describe(%{type: "turn_started", payload: p}),
    do: "turn started (#{get_in(p, ["principal", "display_name"])})"

  defp describe(%{type: "turn_completed", payload: p}), do: "turn completed: #{p["stop_reason"]}"
  defp describe(%{type: "turn_failed", payload: p}), do: "turn failed: #{p["error"]}"
  defp describe(_), do: nil

  defp merge_text(items) do
    items
    |> Enum.chunk_by(&match?({:text, _}, &1))
    |> Enum.flat_map(fn
      [{:text, _} | _] = texts -> ["says: " <> Enum.map_join(texts, fn {:text, t} -> t end)]
      lines -> lines
    end)
  end

  @doc false
  def turn_ended(%Agent{kind: "task"} = agent, %Turn{} = turn) do
    task = Repo.get_by!(Task, agent_id: agent.id)
    output = turn.id |> Agents.turn_text() |> tail(@relay_text_limit)

    task =
      if task.status == "cancelled",
        do: task,
        else: set_status(task, if(turn.status == "failed", do: "failed", else: "idle"), output)

    relay(task, turn, output)
  end

  def turn_ended(_agent, _turn), do: :ok

  defp relay(task, turn, output) do
    principal = Repo.get!(Principal, turn.principal_id)
    message = Repo.get!(Message, turn.message_id)

    conversation_id = message.reply_to_id || task.conversation_id

    front =
      Repo.one!(
        from a in Agent, where: a.conversation_id == ^conversation_id and a.kind == "front"
      )

    steered =
      if message.source == "human",
        do: "#{principal.name} messaged the task directly:\n> #{tail(message.body, 1_000)}\n\n",
        else: ""

    outcome =
      case turn.status do
        "failed" -> "failed: #{turn.error}"
        _ -> "ended (#{turn.stop_reason})"
      end

    body = """
    Task "#{task.title}" (#{task.id}) #{outcome}. Status: #{task.status}.

    #{steered}The task agent's last output:
    #{if output == "", do: "(none)", else: output}
    """

    Agents.send_message(front, principal, body, "core")
  end

  defp set_status(task, status, result \\ nil) do
    changes = if result, do: [status: status, result: result], else: [status: status]
    task = task |> Ecto.Changeset.change(changes) |> Repo.update!()
    Phoenix.PubSub.broadcast(Bree.PubSub, "conversation:" <> task.conversation_id, {:task, task})
    task
  end

  defp tail(text, limit) when byte_size(text) <= limit, do: text
  defp tail(text, limit), do: "…" <> binary_part(text, byte_size(text) - limit, limit)
end
