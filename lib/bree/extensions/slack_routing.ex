defmodule Bree.Extensions.SlackRouting do
  @moduledoc """
  Which Slack messages extensions hear, and who answers them (ADR 0030).

    * A channel an owner granted an extension to **route**: every message in
      it is an event for that extension, and Bree's default front agent
      stays out, unless the extension hands a thread back (`slack.handoff`).
    * A thread an extension's workflow instance **owns** (it posted with `own_thread`):
      every reply in it goes to that workflow instance the same way.
    * A channel an extension may **listen** to: every message is an event
      for it too, and Bree answers mentions as usual.

  Nothing else from Slack enters the stream (ADR 0024).
  """

  require Logger
  import Ecto.Query
  alias Bree.{Events, Repo, Slack}
  alias Bree.Extensions.{Extension, Version}
  alias Bree.Extensions.Actions.Origins
  alias Bree.Slack.Connection

  @doc "Records the message for extensions that hear it. Returns `:routed` when Bree mustn't answer it itself."
  @spec route(Connection.t(), map) :: :routed | :default
  def route(%Connection{} = connection, event) do
    channel = event["channel"]
    thread = event["thread_ts"] || event["ts"]

    owner =
      Origins.find(
        connection.org_id,
        "slack_thread",
        "#{connection.team_id}:#{channel}:#{thread}"
      )

    {routers, listeners} = interested(connection.org_id, channel)

    cond do
      owner != nil ->
        record(connection, event, owner.extension)
        :routed

      routers != [] ->
        record(connection, event, nil)
        tell_if_paused(connection, event, routers)
        :routed

      listeners != [] ->
        record(connection, event, nil)
        :default

      true ->
        :default
    end
  end

  # Extensions with a live version granted to route or listen in the channel.
  defp interested(org_id, channel) do
    rows =
      Repo.all(
        from e in Extension,
          join: v in Version,
          on: v.id == e.active_version_id,
          where: e.org_id == ^org_id,
          select: {e, v.permissions}
      )

    {for({e, p} <- rows, channel in p["slack"]["route"], do: e),
     for({e, p} <- rows, channel in p["slack"]["listen"], do: e)}
  end

  defp record(connection, event, owner) do
    channel = event["channel"]
    thread = event["thread_ts"] || event["ts"]

    principal =
      case Slack.principal_for(connection, event["user"]) do
        {:ok, p} -> %{"id" => p.id, "kind" => "human", "handle" => p.handle, "member" => true}
        _ -> %{"kind" => "human", "member" => false}
      end

    Events.record(connection.org_id, %{
      source: "slack",
      type: "message",
      action: event["subtype"],
      source_delivery_id: "#{channel}:#{event["ts"]}",
      resources: %{
        "channel" => %{"id" => channel},
        "thread" => %{"key" => "#{channel}:#{thread}", "ts" => thread, "extension" => owner}
      },
      causation: %{
        "principal" => principal,
        "external" => %{"provider" => "slack", "user" => event["user"]},
        "hops" => 0
      },
      payload: event
    })
  end

  defp tell_if_paused(connection, event, routers) do
    if Enum.all?(routers, &(&1.status != "active")) do
      with {:ok, token} <- Slack.bot_token(connection) do
        Slack.API.call(token, "chat.postEphemeral", %{
          channel: event["channel"],
          user: event["user"],
          thread_ts: event["thread_ts"],
          text:
            "The workflow that answers this channel is paused, so nobody will reply yet. An owner can resume it with bree extensions resume."
        })
      end
    end

    :ok
  end

  @doc "A deleted Slack message's text goes from the stream too."
  def deleted(%Connection{} = connection, channel, ts) do
    Repo.update_all(
      from(e in Bree.Events.Event,
        where:
          e.org_id == ^connection.org_id and e.source == "slack" and
            e.source_delivery_id == ^"#{channel}:#{ts}"
      ),
      set: [
        payload: %{
          "channel" => channel,
          "ts" => ts,
          "text" => "(deleted in Slack)",
          "deleted" => true
        }
      ]
    )

    :ok
  end

  @doc """
  `slack.handoff`: Bree's default front agent takes the thread over, starting
  from the message at `ts`, and the extension no longer owns the thread.
  """
  def handoff(ctx, %{"channel" => channel, "ts" => ts})
      when is_binary(channel) and is_binary(ts) do
    with [%Connection{} = connection] <-
           Repo.all(from c in Connection, where: c.org_id == ^ctx.org_id and c.status == "active"),
         %Bree.Events.Event{payload: event, resources: resources} <-
           Repo.one(
             from e in Bree.Events.Event,
               where:
                 e.org_id == ^ctx.org_id and e.source == "slack" and
                   e.source_delivery_id == ^"#{channel}:#{ts}"
           ),
         true <- may_hand_off?(ctx, channel, resources) do
      thread = event["thread_ts"] || event["ts"]

      Repo.delete_all(
        from o in "extension_origins",
          where:
            o.org_id == type(^ctx.org_id, :binary_id) and o.kind == "slack_thread" and
              o.ref == ^"#{connection.team_id}:#{channel}:#{thread}" and
              o.extension_id == type(^ctx.extension.id, :binary_id)
      )

      Bree.Slack.Threads.take(connection, event)
      {:ok, %{"handed_off" => "#{channel}:#{thread}"}}
    else
      false -> {:error, "denied", "the extension doesn't answer that channel or thread"}
      nil -> {:error, "not_found", "no message #{ts} in #{channel} reached this extension"}
      _ -> {:error, "failed", "the organization has no single Slack workspace connected"}
    end
  end

  def handoff(_ctx, _), do: {:error, "invalid", "handoff needs channel and ts"}

  defp may_hand_off?(ctx, channel, resources) do
    channel in ctx.version.permissions["slack"]["route"] or
      get_in(resources, ["thread", "extension"]) == ctx.extension.name
  end
end
