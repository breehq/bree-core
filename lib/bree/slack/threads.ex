defmodule Bree.Slack.Threads do
  @moduledoc """
  Slack threads as conversations (ADR 0024). Bree takes in a message only
  when it mentions Bree, or when it's in a DM with Bree. Its thread is the
  conversation, and each mention catches up on what was said in the thread
  since it last took a message in.

  Those messages are recorded when they arrive and handled by the thread's
  `Bree.Slack.ThreadServer`, which also posts the front agent's replies and
  the status of the thread's tasks. Every other message is dropped unrecorded.
  """
  import Ecto.Query
  require Logger

  alias Bree.{Agents, Repo}
  alias Bree.Agents.Agent
  alias Bree.Conversations.Message, as: ConversationMessage
  alias Bree.Slack.{Connection, Message, Post, Thread, ThreadServer}

  @routable_subtypes [nil, "file_share", "thread_broadcast"]

  @doc "A message event from a connected workspace, in its organization's scope."
  def receive(%Connection{} = connection, %{"subtype" => "message_changed"} = event) do
    message = event["message"] || %{}
    previous = event["previous_message"] || %{}

    # An edit that adds a mention of Bree is a new mention; other edits change nothing.
    if mentions?(message["text"], connection) and not mentions?(previous["text"], connection) do
      message
      |> Map.merge(%{"channel" => event["channel"], "channel_type" => event["channel_type"]})
      |> Map.delete("subtype")
      |> then(&receive(connection, &1))
    end

    :ok
  end

  def receive(%Connection{} = connection, %{"subtype" => "message_deleted"} = event),
    do: deleted(connection, event["channel"], event["deleted_ts"])

  def receive(%Connection{} = connection, event) do
    cond do
      is_nil(event["user"]) or event["bot_id"] != nil or event["user"] == connection.bot_user_id ->
        :ok

      event["subtype"] not in @routable_subtypes ->
        :ok

      event["user_team"] != nil and event["user_team"] != connection.team_id ->
        Logger.info("slack message from another workspace in a shared channel ignored",
          channel: event["channel"]
        )

        :ok

      true ->
        case Bree.Extensions.SlackRouting.route(connection, event) do
          :routed -> :ok
          :default -> record(connection, event)
        end
    end
  end

  @doc "Takes a message in as if it mentioned Bree: an extension handed its thread to Bree."
  def take(%Connection{} = connection, event), do: record(connection, event, true)

  defp record(connection, event, taken \\ false) do
    key = event["thread_ts"] || event["ts"]
    channel = event["channel"]

    if taken or mentions?(event["text"], connection) or direct?(event) do
      now = DateTime.utc_now()

      {count, rows} =
        Repo.insert_all(
          Message,
          [
            %{
              id: UUIDv7.generate(),
              org_id: connection.org_id,
              connection_id: connection.id,
              channel: channel,
              ts: event["ts"],
              thread_ts: key,
              slack_user: event["user"],
              status: "received",
              event: event,
              attempts: 0,
              inserted_at: now,
              updated_at: now
            }
          ],
          on_conflict: :nothing,
          conflict_target: [:connection_id, :channel, :ts],
          returning: true
        )

      case {count, rows} do
        {1, [row]} ->
          Logger.info("slack message received",
            channel: channel,
            thread_ts: key,
            slack_message: row.id
          )

          ThreadServer.inbound(connection, row)

        _ ->
          :ok
      end
    end

    :ok
  end

  defp deleted(connection, channel, ts) do
    Bree.Extensions.SlackRouting.deleted(connection, channel, ts)

    case Repo.get_by(Message, connection_id: connection.id, channel: channel, ts: ts) do
      %Message{message_id: id} = row when is_binary(id) ->
        Repo.update_all(from(m in ConversationMessage, where: m.id == ^id),
          set: [body: "(deleted in Slack)"]
        )

        row |> Ecto.Changeset.change(status: "deleted", event: nil) |> Repo.update!()

        Logger.info("slack message deleted; its text is gone from the conversation",
          channel: channel
        )

      %Message{} = row ->
        row |> Ecto.Changeset.change(status: "deleted", event: nil) |> Repo.update!()

      nil ->
        :ok
    end

    :ok
  end

  def get(connection, channel, thread_ts),
    do: Repo.get_by(Thread, connection_id: connection.id, channel: channel, thread_ts: thread_ts)

  def for_conversation(conversation_id),
    do: Repo.get_by(Thread, conversation_id: conversation_id)

  @doc "Whether the text mentions the workspace's Bree."
  def mentions?(text, %Connection{bot_user_id: bot}) when is_binary(text),
    do: String.contains?(text, "<@" <> bot <> ">") or String.contains?(text, "<@" <> bot <> "|")

  def mentions?(_text, _connection), do: false

  @doc "Whether the event is in a DM with Bree alone, where every message is for Bree."
  def direct?(event), do: channel_type(event) == "im"

  def channel_type(%{"channel_type" => type}) when is_binary(type), do: type
  def channel_type(%{"channel" => "D" <> _}), do: "im"
  def channel_type(_), do: "channel"

  ## Hooks from the rest of the core

  @doc "A front agent's run ended: its reply goes to the conversation's thread, if it has one."
  def run_ended(%Agent{kind: "front", conversation_id: id}, run) when is_binary(id) do
    with %Thread{} = thread <- for_conversation(id) do
      now = DateTime.utc_now()

      # The reply is owed from here on, whatever becomes of the thread's server.
      Repo.insert_all(
        Post,
        [
          %{
            id: UUIDv7.generate(),
            org_id: thread.org_id,
            thread_id: thread.id,
            kind: "reply",
            subject_id: run.id,
            status: "pending",
            inserted_at: now,
            updated_at: now
          }
        ],
        on_conflict: :nothing,
        conflict_target: [:kind, :subject_id]
      )

      ThreadServer.notify(thread, {:run_ended, run.id})
    end

    :ok
  end

  def run_ended(_agent, _run), do: :ok

  @doc "A message never reached the front agent: the thread hears why."
  def message_failed(%Agent{kind: "front", conversation_id: id}, message) when is_binary(id) do
    with %Thread{} = thread <- for_conversation(id),
         do: ThreadServer.notify(thread, {:message_failed, message.id})

    :ok
  end

  def message_failed(_agent, _message), do: :ok

  @doc "A task changed: its status message in the conversation's thread follows."
  def task_changed(%{conversation_id: id} = task) when is_binary(id) do
    with %Thread{} = thread <- for_conversation(id),
         do: ThreadServer.notify(thread, {:task, task.id})

    :ok
  end

  def task_changed(_task), do: :ok

  @doc "Messages still waiting to be handled, for the sweeper."
  def stalled(older_than_s) do
    cutoff = DateTime.add(DateTime.utc_now(), -older_than_s)

    Repo.system(fn ->
      Repo.all(
        from m in Message,
          join: c in Connection,
          on: c.id == m.connection_id,
          where: m.status == "received" and m.updated_at < ^cutoff and c.status == "active",
          order_by: m.inserted_at,
          limit: 200,
          select: {c, m}
      )
    end)
  end

  @doc "Replies to runs that have ended, still not posted after `older_than_s`: for the sweeper."
  def unposted(older_than_s) do
    cutoff = DateTime.add(DateTime.utc_now(), -older_than_s)

    Repo.system(fn ->
      Repo.all(
        from p in Post,
          join: t in Thread,
          on: t.id == p.thread_id,
          join: r in Agents.Run,
          on: r.id == p.subject_id,
          where:
            p.kind == "reply" and p.status in ["pending", "posting", "streaming"] and
              r.status != "running" and p.updated_at < ^cutoff,
          order_by: p.inserted_at,
          limit: 200,
          select: {t, r.id}
      )
    end)
  end

  @doc "The front agent of a thread's conversation."
  def front_agent(%Thread{conversation_id: id}),
    do: Repo.one!(from a in Agent, where: a.conversation_id == ^id and a.kind == "front")

  @doc false
  # What the agent has written in a run, read from its log after `seq` and added to `acc`.
  def reply_acc(run_id, {acc, seq} \\ {{[], %{}}, -1}) do
    Repo.all(
      from e in Agents.Event,
        where: e.run_id == ^run_id and e.type == "acp" and e.seq > ^seq,
        order_by: e.seq,
        select: {e.seq, e.payload}
    )
    |> Enum.reduce({acc, seq}, fn {seq, payload}, {acc, _} ->
      {add_chunk(acc, Agents.update_of(payload)), seq}
    end)
  end

  @doc false
  def add_chunk(
        {order, texts},
        %{"sessionUpdate" => "agent_message_chunk", "messageId" => id} = u
      ) do
    t = text(u["content"])

    {if(Map.has_key?(texts, id), do: order, else: [id | order]),
     Map.update(texts, id, t, &(&1 <> t))}
  end

  def add_chunk({order, texts}, %{"sessionUpdate" => "agent_message", "messageId" => id} = u) do
    t = u["content"] |> List.wrap() |> Enum.map_join(&text/1)
    {if(Map.has_key?(texts, id), do: order, else: [id | order]), Map.put(texts, id, t)}
  end

  def add_chunk(acc, _update), do: acc

  @doc false
  def joined({order, texts}) do
    order
    |> Enum.reverse()
    |> Enum.map(&String.trim(texts[&1]))
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp text(%{"type" => "text", "text" => t}), do: t
  defp text(_), do: ""
end
