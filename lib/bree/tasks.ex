defmodule Bree.Tasks do
  @moduledoc """
  Work a front agent delegates (ADR 0008). Each task has its own task agent and
  workspace. People and the front agent can follow and steer a task; every
  message goes through the task agent's turn coordinator, attributed to its
  principal, and the outcome of every task turn is relayed to the front agent.
  """

  import Ecto.Query
  alias Bree.{Agents, Audit, Repo}
  alias Bree.Accounts.Principal
  alias Bree.Agents.{Agent, Turn}
  alias Bree.Conversations.Message
  alias Bree.Tasks.Task

  @relay_text_limit 4_000

  @doc """
  Starts a task for `principal`, asked for by the front agent of the conversation,
  in the environment `attrs[:environment]` names (or the organization's only one).
  """
  def start(%Agent{kind: "front"} = front, %Principal{} = principal, attrs) do
    changeset = Task.changeset(%Task{}, attrs)

    with true <- changeset.valid? || {:error, changeset},
         {:ok, env} <- Bree.Environments.for_task(front.org_id, attrs[:environment]) do
      start(front, principal, changeset, env)
    end
  end

  defp start(front, principal, changeset, env) do
    org = Repo.get!(Bree.Accounts.Organization, front.org_id)
    build = env.build_id && Repo.get(Bree.Builds.Build, env.build_id)

    {:ok, task} =
      Repo.transact(fn ->
        agent = Agents.create_agent!(org, front.conversation_id, "task")

        task =
          changeset
          |> Ecto.Changeset.change(
            org_id: org.id,
            conversation_id: front.conversation_id,
            agent_id: agent.id,
            environment_id: env.id,
            repository_id: build && build.repository_id,
            ref: build && build.repository_id && build.ref,
            commit: build && build.repository_id && build.commit,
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
      data: %{title: task.title, environment: env.name}
    )

    {:ok, _} = Agents.send_message(agent!(task), principal, task.intent, "front_agent")
    {:ok, task}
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

  @doc "A message for the task agent: from a person steering directly, or from the front agent."
  def message(%Task{status: "cancelled"}, _principal, _body, _source), do: {:error, :cancelled}

  def message(%Task{} = task, %Principal{} = principal, body, source)
      when source in ["human", "front_agent"] do
    with {:ok, result} <- Agents.send_message(agent!(task), principal, body, source) do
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
      environment: Bree.Environments.get!(task.org_id, task.environment_id).name,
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

    front =
      Repo.one!(
        from a in Agent, where: a.conversation_id == ^task.conversation_id and a.kind == "front"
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
