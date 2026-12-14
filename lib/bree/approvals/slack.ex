defmodule Bree.Approvals.Slack do
  @moduledoc """
  Approvals put to people in Slack (ADR 0035): a direct message to each
  recipient who linked Slack, in the first workspace they linked, with a
  button per option they may choose and Decline. Each message is recorded,
  and once the approval is closed every copy is edited to show the outcome
  without its buttons. A click counts as the person who clicked, under the
  same rules as the API; agents can't click.
  """

  require Logger
  import Ecto.Query
  alias Bree.{Approvals, Repo, Scope, Slack}
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Approvals.{Approval, Message}
  alias Bree.Slack.{API, Connection}

  @prefix "bree_approval:"

  @doc """
  Asks the approval's recipients. `{:ok, [{principal, :ok | {:error, reason}}]}`
  when at least one message went out, else `{:error, reason}`.
  """
  def ask(approval, noun \\ nil)

  def ask(%Approval{status: "pending"} = a, noun) do
    Repo.with_org(a.org_id, fn ->
      kind = Approvals.kind(a)

      with {:ok, connections} <- connections(a.org_id),
           {:ok, asks} <- asks(kind.recipients(a), connections, noun) do
        text = kind.prompt(a)
        results = Enum.map(asks, &{elem(&1, 0), post(&1, a, kind, text)})

        if Enum.any?(results, &match?({_, :ok}, &1)),
          do: {:ok, results},
          else:
            {:error,
             "messaging every #{noun || "person who may decide"} in Slack failed: " <>
               Enum.map_join(for({p, {:error, e}} <- results, do: {p, e}), "; ", fn {p, e} ->
                 "#{p.handle}: #{e}"
               end)}
      end
    end)
  end

  def ask(_, _), do: {:error, "it isn't pending"}

  defp connections(org_id) do
    case Repo.all(from c in Connection, where: c.org_id == ^org_id and c.status == "active") do
      [] -> {:error, "Slack isn't connected (an owner runs bree slack connect)"}
      connections -> {:ok, connections}
    end
  end

  defp asks(recipients, connections, noun) do
    asks =
      for p <- recipients,
          {connection, user} <-
            Enum.take(
              for(c <- connections, u = Slack.linked_user(c, p), u != nil, do: {c, u}),
              1
            ),
          do: {p, connection, user}

    if asks == [],
      do:
        {:error,
         "no #{noun || "one who may decide"} has linked their Slack account (bree slack link)"},
      else: {:ok, asks}
  end

  defp post({principal, connection, user}, a, kind, text) do
    with {:ok, token} <- Slack.bot_token(connection),
         {:ok, %{"ts" => ts} = posted} <-
           API.call(token, "chat.postMessage", %{
             channel: user,
             text: text,
             blocks: [section(text), buttons(a, kind, principal)]
           }) do
      channel = posted["channel"] || user

      Repo.insert!(%Message{
        org_id: a.org_id,
        approval_id: a.id,
        principal_id: principal.id,
        team_id: connection.team_id,
        channel: channel,
        ts: ts,
        text: text
      })

      :ok
    else
      error ->
        message =
          case error do
            {:error, e} when is_binary(e) -> e
            {:error, {:rate_limited, s}} -> "rate limited for #{s}s"
            other -> inspect(other)
          end

        Logger.error("asking #{principal.handle} in Slack failed: #{message}",
          org_id: a.org_id,
          approval_id: a.id,
          approval_kind: a.kind,
          principal_id: principal.id,
          team_id: connection.team_id
        )

        {:error, message}
    end
  end

  @doc "A section of mrkdwn, cut to what Slack accepts (3,000 characters)."
  def section(text) do
    text =
      if String.length(text) > 2_900,
        do: String.slice(text, 0, 2_900) <> "\n… (the rest: bree approvals show)",
        else: text

    %{type: "section", text: %{type: "mrkdwn", text: text}}
  end

  defp buttons(a, kind, principal) do
    approve =
      kind.options(a, principal)
      |> Enum.with_index()
      |> Enum.map(fn {o, i} ->
        button(kind.option_label(o), "approve:#{o}", a, if(i == 0, do: "primary"))
      end)

    %{type: "actions", elements: approve ++ [button("Decline", "decline", a, "danger")]}
  end

  defp button(label, action, a, style) do
    %{
      type: "button",
      text: %{type: "plain_text", text: label},
      action_id: @prefix <> action <> ":" <> a.id,
      value: a.id
    }
    |> then(&if(style, do: Map.put(&1, :style, style), else: &1))
  end

  @doc "Slack reads <, > and & as markup: escaped, so words can't become links or mentions."
  def esc(text),
    do:
      to_string(text)
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")

  @doc "Lines of what the agent was doing, as a code block, or an empty string."
  def recent(%Approval{context: %{"recent" => [_ | _] = lines}}),
    do:
      "\n*What it was doing:*\n```" <>
        (lines |> Enum.map_join("\n", &esc/1) |> String.replace("```", "'''")) <> "```"

  def recent(_), do: ""

  ## Closing

  @doc "Edits the approval's open messages to show its outcome. Returns those left open."
  def close_messages(approval_id, at) do
    a = Repo.get!(Approval, approval_id)
    kind = Approvals.kind(a)

    by =
      a.decided_by_id &&
        Repo.one(
          from p in Principal,
            where: p.id == ^a.decided_by_id,
            select: coalesce(p.name, p.handle)
        )

    outcome =
      if function_exported?(kind, :outcome_text, 3),
        do: kind.outcome_text(a, by, at),
        else: outcome_text(a, by, at)

    Repo.all(from m in Message, where: m.approval_id == ^a.id and is_nil(m.closed_at))
    |> Enum.reject(&close_message(&1, a, outcome))
  end

  @doc "Slack's own rendering of a time, in the reader's time zone."
  def when_text(at), do: "<!date^#{at}^{date_short_pretty} at {time}|#{DateTime.from_unix!(at)}>"

  defp outcome_text(a, by, at) do
    who = if by, do: " by *#{esc(by)}*", else: ""

    case a.status do
      "approved" -> "Approved#{who} #{when_text(at)}."
      "declined" -> "Declined#{who} #{when_text(at)}."
      "expired" -> "Nobody decided in time; it expired #{when_text(at)}."
      "ended" -> "No longer needed: the work ended #{when_text(at)}."
      other -> "#{String.capitalize(other)} #{when_text(at)}."
    end
  end

  defp close_message(m, a, outcome) do
    meta = [org_id: a.org_id, approval_id: a.id, approval_kind: a.kind, team_id: m.team_id]

    result =
      with %Connection{} = c <-
             Repo.one(
               from c in Connection,
                 where: c.team_id == ^m.team_id and c.status == "active"
             ) || {:error, "the Slack workspace isn't connected any more"},
           {:ok, token} <- Slack.bot_token(c) do
        API.call(token, "chat.update", %{
          channel: m.channel,
          ts: m.ts,
          text: m.text <> "\n" <> outcome,
          blocks: [
            section(m.text),
            %{type: "context", elements: [%{type: "mrkdwn", text: outcome}]}
          ]
        })
      end

    case result do
      {:ok, _} ->
        Repo.update!(Ecto.Changeset.change(m, closed_at: DateTime.utc_now()))
        true

      {:error, e}
      when e in ["message_not_found", "channel_not_found", "cant_update_message"] or
             e == "the Slack workspace isn't connected any more" ->
        Logger.warning("an approval message can't be edited: #{e}", meta)
        Repo.update!(Ecto.Changeset.change(m, closed_at: DateTime.utc_now()))
        true

      {:error, e} ->
        Logger.error("editing an approval message failed: #{inspect(e)}", meta)
        false
    end
  end

  ## Clicks

  @doc "Whether a Slack action is one of these buttons."
  def ours?(%{"action_id" => @prefix <> _}), do: true
  def ours?(_), do: false

  @doc "Someone clicked a button: decided as the person who clicked."
  def click(%Connection{} = connection, payload, %{"action_id" => @prefix <> rest}) do
    {decision, id} =
      case String.split(rest, ":") do
        ["approve", option, id] -> {{:approve, option}, id}
        ["decline", id] -> {:decline, id}
      end

    user = get_in(payload, ["user", "id"])

    {approval, result} =
      Repo.with_org(connection.org_id, fn ->
        approval =
          case Ecto.UUID.cast(id) do
            {:ok, id} -> Repo.get_by(Approval, id: id, org_id: connection.org_id)
            :error -> nil
          end

        result =
          case Slack.principal_for(connection, user) do
            {:ok, %Principal{kind: "human"} = principal} ->
              org = Repo.get!(Organization, connection.org_id)
              Approvals.decide(Scope.new(org, principal), id, decision)

            _ ->
              {:error, :unlinked}
          end

        {approval, result}
      end)

    Logger.info("approval decided by click: #{inspect(elem(result, 0))}",
      org_id: connection.org_id,
      approval_id: id
    )

    reply(connection, payload, approval, result)
    :ok
  end

  defp reply(connection, payload, approval, result) do
    kind = approval && Approvals.kind(approval)

    text =
      if kind && function_exported?(kind, :click_reply, 2),
        do: kind.click_reply(approval, result),
        else: click_reply(result)

    with text when is_binary(text) <- text,
         {:ok, token} <- Slack.bot_token(connection),
         channel when is_binary(channel) <- get_in(payload, ["channel", "id"]) do
      case API.call(token, "chat.postMessage", %{channel: channel, text: text}) do
        {:ok, _} ->
          :ok

        {:error, e} ->
          Logger.warning("replying to an approval click failed: #{inspect(e)}",
            org_id: connection.org_id
          )
      end
    end
  end

  @doc "The reply to a click that isn't particular to a kind."
  def click_reply({:ok, _}), do: nil
  def click_reply({:error, {:not_pending, s}}), do: "That's already #{s}."
  def click_reply({:error, {:forbidden, why}}), do: "You can't decide this one: #{why}."
  def click_reply({:error, :forbidden}), do: "You can't decide this one."

  def click_reply({:error, :unlinked}),
    do: "Link your Slack account to Bree first: bree slack link"

  def click_reply({:error, :not_found}), do: "That's no longer there."
  def click_reply({:error, e}), do: "That didn't work: #{inspect(e)}"
end
