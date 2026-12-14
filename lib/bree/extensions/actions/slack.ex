defmodule Bree.Extensions.Actions.Slack do
  @moduledoc """
  Slack for extensions: posting and updating in channels it was granted, in
  threads it owns or started, and direct messages when granted. A button may carry an **intent**: the exact
  action a click by a member authorizes, stored by the core when it's posted
  (ADR 0030). A click on any of an extension's buttons is an event for the
  workflow instance that posted it.
  """

  import Ecto.Query
  alias Bree.Repo
  alias Bree.Slack.{API, Connection}
  alias Bree.Extensions.Actions.{Origins, People}

  @max_buttons 5

  def call(ctx, "slack.post", args, _seq) do
    with {:ok, connection, token} <- connection(ctx),
         {:ok, channel, thread_ts} <- where_to(ctx, connection, args),
         :ok <- may_own(ctx, connection, channel, thread_ts, args["own_thread"] == true),
         {:ok, blocks} <- blocks(ctx, args) do
      params = %{
        channel: channel,
        text: text(args),
        thread_ts: thread_ts,
        blocks: blocks,
        unfurl_links: false
      }

      case API.call(token, "chat.postMessage", params) do
        {:ok, %{"ts" => ts} = answer} ->
          ch = answer["channel"] || channel

          if args["own_thread"] == true,
            do:
              Origins.record(
                ctx,
                "slack_thread",
                "#{connection.team_id}:#{ch}:#{thread_ts || ts}"
              )

          Origins.record(ctx, "slack_message", "#{connection.team_id}:#{ch}:#{ts}")
          audit(ctx, "post", ch)
          {:ok, %{"channel" => ch, "ts" => ts}}

        {:error, e} ->
          slack_error(e)
      end
    end
  end

  def call(ctx, "slack.update", %{"channel" => ch, "ts" => ts} = args, _seq)
      when is_binary(ch) and is_binary(ts) do
    with {:ok, connection, token} <- connection(ctx),
         true <-
           Origins.find(ctx.org_id, "slack_message", "#{connection.team_id}:#{ch}:#{ts}")
           |> owned?(ctx) || {:error, "denied", "the extension didn't post that message"},
         {:ok, blocks} <- blocks(ctx, args) do
      case API.call(token, "chat.update", %{channel: ch, ts: ts, text: text(args), blocks: blocks}) do
        {:ok, _} -> {:ok, %{"channel" => ch, "ts" => ts}}
        {:error, e} -> slack_error(e)
      end
    end
  end

  def call(_ctx, "slack.update", _, _), do: {:error, "invalid", "update needs channel and ts"}

  def call(ctx, "slack.dm", args, _seq) do
    with true <-
           ctx.version.permissions["slack"]["dm"] ||
             {:error, "denied", "the extension wasn't granted slack.dm"},
         {:ok, connection, token} <- connection(ctx),
         {:ok, user} <- recipient(ctx, args),
         {:ok, blocks} <- blocks(ctx, args) do
      case API.call(token, "chat.postMessage", %{channel: user, text: text(args), blocks: blocks}) do
        {:ok, %{"ts" => ts} = answer} ->
          ch = answer["channel"] || user

          Origins.record(ctx, "slack_message", "#{connection.team_id}:#{ch}:#{ts}")
          audit(ctx, "dm", user)
          {:ok, %{"channel" => ch, "ts" => ts}}

        {:error, e} ->
          slack_error(e)
      end
    end
  end

  def call(ctx, "slack.handoff", args, _seq), do: Bree.Extensions.SlackRouting.handoff(ctx, args)

  def call(_ctx, action, _args, _seq), do: {:error, "invalid", "#{action} isn't an action"}

  # Owning a thread sends every reply in it to the workflow instance, so an extension may
  # own only a thread it started, or one in a channel it may listen to or route.
  defp may_own(_ctx, _connection, _channel, _thread, false), do: :ok
  defp may_own(_ctx, _connection, _channel, nil, true), do: :ok

  defp may_own(ctx, connection, channel, thread, true) do
    slack = ctx.version.permissions["slack"]

    cond do
      channel in slack["listen"] or channel in slack["route"] ->
        :ok

      Origins.find(ctx.org_id, "slack_message", "#{connection.team_id}:#{channel}:#{thread}")
      |> owned?(ctx) ->
        :ok

      true ->
        {:error, "denied",
         "the extension may own only threads it started, or threads in channels it listens to or routes"}
    end
  end

  defp owned?(nil, _ctx), do: false
  defp owned?(origin, ctx), do: origin.extension_id == ctx.extension.id

  # A thread the extension owns, or started with its own post, needs no `post` grant.
  defp where_to(ctx, connection, %{"thread" => %{"channel" => ch, "ts" => ts}})
       when is_binary(ch) and is_binary(ts) do
    if ch in ctx.version.permissions["slack"]["post"] or thread_owned?(ctx, connection, ch, ts),
      do: {:ok, ch, ts},
      else: {:error, "denied", "the extension may not post in #{ch}, and doesn't own that thread"}
  end

  defp where_to(ctx, _connection, %{"channel" => ch}) when is_binary(ch) do
    if ch in ctx.version.permissions["slack"]["post"],
      do: {:ok, ch, nil},
      else: {:error, "denied", "the extension may not post in #{ch}"}
  end

  defp where_to(_ctx, _connection, _),
    do: {:error, "invalid", "post needs channel, or thread with channel and ts"}

  defp thread_owned?(ctx, connection, channel, ts) do
    ref = "#{connection.team_id}:#{channel}:#{ts}"

    owned?(Origins.find(ctx.org_id, "slack_thread", ref), ctx) or
      owned?(Origins.find(ctx.org_id, "slack_message", ref), ctx)
  end

  defp recipient(ctx, %{"person" => handle}) when is_binary(handle) do
    case People.find(ctx.org_id, %{"handle" => handle}) do
      nil ->
        {:error, "not_found", "no member #{handle}"}

      p ->
        case People.view(ctx.org_id, p)["slack_user"] do
          nil -> {:error, "not_found", "#{handle} hasn't linked Slack"}
          user -> {:ok, user}
        end
    end
  end

  defp recipient(_ctx, %{"slack_user" => "U" <> _ = user}), do: {:ok, user}
  defp recipient(_ctx, _), do: {:error, "invalid", "dm needs person (a handle) or slack_user"}

  defp connection(ctx) do
    case Repo.all(from c in Connection, where: c.org_id == ^ctx.org_id and c.status == "active") do
      [c] ->
        case Bree.Slack.bot_token(c) do
          {:ok, token} -> {:ok, c, token}
          {:error, m} -> {:error, "failed", m}
        end

      [] ->
        {:error, "failed", "the organization has no Slack workspace connected"}

      _ ->
        {:error, "failed", "the organization has several Slack workspaces"}
    end
  end

  defp text(%{"text" => t}) when is_binary(t), do: String.slice(t, 0, 3000)
  defp text(_), do: ""

  defp blocks(_ctx, %{"buttons" => nil}), do: {:ok, nil}
  defp blocks(_ctx, args) when not is_map_key(args, "buttons"), do: {:ok, nil}

  defp blocks(ctx, %{"buttons" => buttons} = args)
       when is_list(buttons) and length(buttons) <= @max_buttons do
    stored =
      Enum.reduce_while(buttons, {:ok, []}, fn b, {:ok, acc} ->
        case button(ctx, b) do
          {:ok, el} -> {:cont, {:ok, [el | acc]}}
          e -> {:halt, e}
        end
      end)

    with {:ok, elements} <- stored do
      {:ok,
       [
         %{
           type: "section",
           text: %{type: "mrkdwn", text: text(args) |> String.slice(0, 2900) |> nonblank()}
         },
         %{type: "actions", elements: Enum.reverse(elements)}
       ]}
    end
  end

  defp blocks(_ctx, _), do: {:error, "invalid", "buttons is a list of at most #{@max_buttons}"}

  defp nonblank(""), do: " "
  defp nonblank(t), do: t

  defp button(ctx, %{"id" => id, "label" => label} = b) when is_binary(id) and is_binary(label) do
    intent = b["intent"]

    with :ok <- intent_ok(ctx, intent) do
      record =
        Repo.insert!(%Bree.Extensions.Intent{
          org_id: ctx.org_id,
          extension_id: ctx.extension.id,
          workflow_instance_id: ctx.instance.id,
          button: id,
          action: intent && intent["action"],
          arguments: (intent && intent["arguments"]) || %{},
          label: String.slice(label, 0, 75)
        })

      element = %{
        type: "button",
        text: %{type: "plain_text", text: String.slice(label, 0, 75)},
        action_id: "bree_ext:" <> record.id,
        value: id
      }

      element =
        if b["style"] in ["primary", "danger"],
          do: Map.put(element, :style, b["style"]),
          else: element

      element =
        if intent,
          do:
            Map.put(element, :confirm, %{
              title: %{type: "plain_text", text: "Confirm"},
              text: %{
                type: "mrkdwn",
                text: Bree.Extensions.Intent.describe(record) |> String.slice(0, 300)
              },
              confirm: %{type: "plain_text", text: "Do it"},
              deny: %{type: "plain_text", text: "Cancel"}
            }),
          else: element

      {:ok, element}
    end
  end

  defp button(_ctx, _), do: {:error, "invalid", "a button needs id and label"}

  defp intent_ok(_ctx, nil), do: :ok

  defp intent_ok(ctx, %{"action" => action, "arguments" => args})
       when is_binary(action) and is_map(args) do
    shown =
      Bree.Extensions.Intent.describe(%Bree.Extensions.Intent{action: action, arguments: args})

    if String.length(shown) > 300 do
      {:error, "invalid",
       "an intent must fit its confirmation in 300 characters, so the person sees all of it; this one is #{String.length(shown)}"}
    else
      intent_known(ctx, action, args)
    end
  end

  defp intent_ok(_ctx, _), do: {:error, "invalid", "an intent has action and arguments"}

  defp intent_known(ctx, action, args) do
    if action in Bree.Extensions.Intent.actions(),
      do: Bree.Extensions.Intent.permitted(ctx, action, args),
      else:
        {:error, "invalid",
         "an intent's action is one of #{Enum.join(Bree.Extensions.Intent.actions(), ", ")}"}
  end

  defp audit(ctx, what, where) do
    Bree.Audit.record!(ctx.org_id, "extension.slack",
      principal_id: Bree.Extensions.Actions.attributed(ctx),
      subject: ctx.instance,
      data: %{extension: ctx.extension.name, what: what, where: where}
    )
  end

  defp slack_error({:rate_limited, s}),
    do: {:error, "limited", "Slack is rate limiting", %{"retry_after" => s}}

  defp slack_error(e) when is_binary(e), do: {:error, "failed", "Slack said #{e}"}
  defp slack_error(e), do: {:error, "failed", inspect(e)}
end
