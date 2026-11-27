defmodule Bree.Agents do
  @moduledoc """
  Agent sessions, their turns and their events. Work for an agent is always a
  message turned into a queued turn; `Bree.Agents.Server` runs the queue.
  """

  import Ecto.Query
  alias Ecto.Multi
  alias Bree.{Audit, Repo}
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Agents.{Agent, Event, Server, Turn}
  alias Bree.Conversations.Message

  @pubsub Bree.PubSub

  def topic(%Agent{id: id}), do: topic(id)
  def topic(agent_id) when is_binary(agent_id), do: "agent:" <> agent_id

  def subscribe(agent), do: Phoenix.PubSub.subscribe(@pubsub, topic(agent))

  def broadcast(agent_id, message),
    do: Phoenix.PubSub.broadcast(@pubsub, topic(agent_id), message)

  @doc "Creates a pending agent. The actor is created when the agent's server first runs."
  def create_agent!(%Organization{} = org, conversation_id, kind, opts \\ [])
      when kind in ["front", "task"] do
    Repo.insert!(%Agent{
      org_id: org.id,
      conversation_id: conversation_id,
      kind: kind,
      harness: opts[:harness] || "claude-code",
      model: opts[:model],
      actor_name: actor_name(kind),
      status: "pending"
    })
  end

  defp actor_name(kind) do
    suffix = :crypto.strong_rand_bytes(8) |> Base.encode32(case: :lower, padding: false)
    "#{String.first(kind)}-#{suffix}"
  end

  def get_agent!(org_id, id), do: Repo.get_by!(Agent, id: id, org_id: org_id)

  @doc """
  Sends a message to an agent as `principal` and queues a turn for it. `source` is
  `"human"`, `"front_agent"` or `"core"`. `reply_to:` names the conversation
  a task turn's outcome is relayed to, when it isn't the agent's own.
  """
  def send_message(%Agent{} = agent, %Principal{} = principal, body, source, opts \\ []) do
    Multi.new()
    |> Multi.insert(
      :message,
      %Message{
        org_id: agent.org_id,
        conversation_id: agent.conversation_id,
        agent_id: agent.id,
        principal_id: principal.id,
        source: source,
        reply_to_id: opts[:reply_to]
      }
      |> Message.changeset(%{body: body})
    )
    |> Multi.insert(:turn, fn %{message: m} ->
      %Turn{
        org_id: agent.org_id,
        agent_id: agent.id,
        message_id: m.id,
        principal_id: principal.id,
        status: "queued"
      }
    end)
    |> Repo.transact()
    |> case do
      {:ok, %{message: message, turn: turn}} ->
        Audit.record!(agent.org_id, "message.sent",
          principal_id: principal.id,
          agent_id: agent.id,
          subject: message,
          data: %{source: source}
        )

        broadcast(agent.id, {:turn, turn})
        Server.kick(agent)
        {:ok, %{message: message, turn: turn}}

      {:error, _step, changeset, _} ->
        {:error, changeset}
    end
  end

  @doc "Cancels a queued or running turn."
  def cancel_turn(%Agent{} = agent, %Principal{} = principal, turn_id) do
    Audit.record!(agent.org_id, "turn.cancel", principal_id: principal.id, agent_id: agent.id)
    Server.cancel(agent, turn_id)
  end

  def get_turn!(%Agent{id: agent_id}, id), do: Repo.get_by!(Turn, id: id, agent_id: agent_id)

  def next_queued_turn(agent_id) do
    Repo.one(
      from t in Turn,
        where: t.agent_id == ^agent_id and t.status == "queued",
        order_by: [asc: t.inserted_at, asc: t.id],
        limit: 1
    )
  end

  def running_turn(agent_id) do
    Repo.one(from t in Turn, where: t.agent_id == ^agent_id and t.status == "running", limit: 1)
  end

  def has_queued_or_running?(agent_id) do
    Repo.exists?(
      from t in Turn, where: t.agent_id == ^agent_id and t.status in ["queued", "running"]
    )
  end

  def update_turn!(%Turn{} = turn, attrs) do
    turn = turn |> Ecto.Changeset.change(attrs) |> Repo.update!()
    broadcast(turn.agent_id, {:turn, turn})
    turn
  end

  def update_agent!(%Agent{} = agent, attrs),
    do: agent |> Ecto.Changeset.change(attrs) |> Repo.update!()

  def message_for(%Turn{message_id: id}), do: Repo.get!(Message, id)

  @doc "Stores a runner event once (by `seq`) and advances the agent's cursor."
  def store_event!(%Agent{} = agent, %{"seq" => seq, "type" => type} = raw) do
    turn_id = if valid_uuid?(raw["turn_id"]), do: raw["turn_id"]

    {_, rows} =
      Repo.insert_all(
        Event,
        [
          %{
            id: UUIDv7.generate(),
            org_id: agent.org_id,
            agent_id: agent.id,
            turn_id: turn_id,
            seq: seq,
            type: type,
            payload: raw,
            inserted_at: DateTime.utc_now()
          }
        ],
        on_conflict: :nothing,
        conflict_target: [:agent_id, :seq],
        returning: true
      )

    Repo.update_all(from(a in Agent, where: a.id == ^agent.id and a.event_cursor < ^seq),
      set: [event_cursor: seq]
    )

    case rows do
      [event] -> broadcast(agent.id, {:event, event})
      [] -> :ok
    end

    rows
  end

  defp valid_uuid?(value), do: is_binary(value) and match?({:ok, _}, Ecto.UUID.cast(value))

  def list_events(agent_id, after_seq, limit \\ 500) do
    Repo.all(
      from e in Event,
        where: e.agent_id == ^agent_id and e.seq > ^after_seq,
        order_by: e.seq,
        limit: ^limit
    )
  end

  @doc "The agent's text output in a turn, in order."
  def turn_text(turn_id) do
    Repo.all(
      from e in Event,
        where: e.turn_id == ^turn_id and e.type == "acp_update",
        order_by: e.seq,
        select: e.payload
    )
    |> Enum.map_join(fn p ->
      case p do
        %{
          "acp" => %{
            "update" => %{
              "sessionUpdate" => "agent_message_chunk",
              "content" => %{"type" => "text", "text" => t}
            }
          }
        } ->
          t

        _ ->
          ""
      end
    end)
  end

  @doc "Agents with work in flight in every organization, for restarting their servers."
  def agents_with_work do
    Repo.system(fn ->
      Repo.all(
        from t in Turn,
          where: t.status in ["queued", "running"],
          distinct: true,
          select: %{id: t.agent_id, org_id: t.org_id}
      )
    end)
  end
end
