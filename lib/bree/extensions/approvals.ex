defmodule Bree.Extensions.Approvals do
  @moduledoc """
  Asking owners to approve what a version of an extension needs (ADR 0030),
  where they are: a direct message in Slack to each owner who linked Slack,
  listing what it needs in the core's own words, with Approve and Decline.
  A click counts only from an owner, as themselves; agents can't click.

  Once the version is decided (by a click, the CLI or the API) or replaced,
  every copy is edited to say what happened, by whom and when, without its
  buttons. When no owner can be asked, the version keeps why
  (`approval_error`), the activity feed shows it and it's logged as an error.
  """

  require Logger
  import Ecto.Query
  alias Bree.{Audit, Jobs, Repo, Scope, Slack}
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Extensions.{ApprovalMessage, Extension, Manifest, Version}
  alias Bree.Slack.{API, Channels, Connection}

  @doc """
  Asks the organization's owners to approve the pending version. `new` is
  what's new in it beyond the active version; empty when it needs approving
  as a whole.
  """
  def request(%Version{status: "pending"} = v, new) do
    ext = Repo.get!(Extension, v.extension_id)
    active = ext.active_version_id && Repo.get(Version, ext.active_version_id)
    text = text(ext, v, lines(v, active, new), new == [] or active == nil)

    sent =
      with {:ok, connections} <- connections(v.org_id),
           {:ok, asks} <- asks(v.org_id, connections) do
        asks
        |> Enum.map(&ask(&1, v, ext, text))
        |> then(fn results ->
          if Enum.any?(results, &match?({:ok, _}, &1)),
            do: {:ok, results},
            else: {:error, "messaging every owner in Slack failed: " <> failures(results)}
        end)
      end

    case sent do
      {:ok, results} -> asked(v, ext, results)
      {:error, reason} -> unasked(v, ext, reason)
    end
  end

  def request(_version, _new), do: :ok

  defp lines(v, active, new) do
    label =
      Channels.labeler(
        v.org_id,
        Manifest.channels(v.permissions) ++ Manifest.channels(active && active.permissions)
      )

    if new == [],
      do: Manifest.approval(v.manifest, label),
      else: Manifest.new_approval(v.manifest, active && active.manifest, label)
  end

  defp text(ext, v, lines, whole?) do
    "*#{ext.name}* (an extension) wants to #{if whole?, do: "run with", else: "add"}:\n" <>
      Enum.map_join(lines, "\n", fn {area, detail} -> "• #{area}: #{detail}" end) <>
      "\nVersion #{String.slice(v.digest, 0, 24)}. Approve only if you trust what it does with these."
  end

  defp connections(org_id) do
    case Repo.all(from c in Connection, where: c.org_id == ^org_id and c.status == "active") do
      [] -> {:error, "Slack isn't connected (an owner runs bree slack connect)"}
      connections -> {:ok, connections}
    end
  end

  # Each human owner with a linked Slack account, in the first workspace they linked.
  defp asks(org_id, connections) do
    owners =
      Repo.all(
        from p in Principal,
          where: p.org_id == ^org_id and p.role == "owner" and p.kind == "human",
          order_by: p.handle
      )

    asks =
      for owner <- owners,
          {connection, user} <-
            Enum.take(
              for(c <- connections, u = Slack.linked_user(c, owner), u != nil, do: {c, u}),
              1
            ),
          do: {owner, connection, user}

    if asks == [],
      do: {:error, "no owner has linked their Slack account (bree slack link)"},
      else: {:ok, asks}
  end

  defp ask({owner, connection, user}, v, ext, text) do
    with {:ok, token} <- Slack.bot_token(connection),
         {:ok, %{"channel" => channel, "ts" => ts}} <-
           API.call(token, "chat.postMessage", %{
             channel: user,
             text: text,
             blocks: blocks(text, v)
           }) do
      Repo.insert!(%ApprovalMessage{
        org_id: v.org_id,
        version_id: v.id,
        principal_id: owner.id,
        team_id: connection.team_id,
        channel: channel,
        ts: ts,
        text: text
      })

      {:ok, owner}
    else
      error ->
        message =
          case error do
            {:error, e} when is_binary(e) -> e
            {:error, {:rate_limited, s}} -> "rate limited for #{s}s"
            other -> inspect(other)
          end

        Logger.error(
          "asking #{owner.handle} to approve #{ext.name} in Slack failed: #{message}",
          org_id: v.org_id,
          extension: ext.name,
          version_id: v.id,
          principal_id: owner.id,
          team_id: connection.team_id
        )

        {:error, owner, message}
    end
  end

  defp failures(results),
    do:
      Enum.map_join(for({:error, o, e} <- results, do: {o, e}), "; ", fn {o, e} ->
        "#{o.handle}: #{e}"
      end)

  defp asked(v, ext, results) do
    if v.approval_error, do: Repo.update!(Ecto.Changeset.change(v, approval_error: nil))

    Audit.record!(v.org_id, "extension.approval_requested",
      subject: v,
      data: %{
        asked: for({:ok, o} <- results, do: o.handle),
        failed: for({:error, o, e} <- results, do: %{owner: o.handle, error: e})
      }
    )

    Logger.info("asked owners to approve #{ext.name}",
      org_id: v.org_id,
      extension: ext.name,
      version_id: v.id
    )

    :ok
  end

  defp unasked(v, ext, reason) do
    v = Repo.update!(Ecto.Changeset.change(v, approval_error: reason))

    Audit.record!(v.org_id, "extension.approval_undelivered",
      subject: v,
      outcome: "error",
      data: %{reason: reason}
    )

    Logger.error(
      "no owner could be asked to approve #{ext.name} #{String.slice(v.digest, 0, 24)}: #{reason}",
      org_id: v.org_id,
      extension: ext.name,
      version_id: v.id
    )

    :ok
  end

  # Slack refuses a section longer than 3,000 characters.
  defp section(text) do
    text =
      if String.length(text) > 2_900,
        do: String.slice(text, 0, 2_900) <> "\n… (the rest: bree extensions show)",
        else: text

    %{type: "section", text: %{type: "mrkdwn", text: text}}
  end

  defp blocks(text, v) do
    [
      section(text),
      %{
        type: "actions",
        elements: [
          %{
            type: "button",
            style: "primary",
            text: %{type: "plain_text", text: "Approve"},
            action_id: "bree_ext_version:approve:" <> v.id,
            value: v.id
          },
          %{
            type: "button",
            style: "danger",
            text: %{type: "plain_text", text: "Decline"},
            action_id: "bree_ext_version:decline:" <> v.id,
            value: v.id
          }
        ]
      }
    ]
  end

  @doc """
  Who was asked to approve each of the versions, and why nobody was when
  nobody was: `%{version_id => %{asked: [handle], error: reason | nil}}`.
  """
  def status(versions) do
    ids = Enum.map(versions, & &1.id)

    asked =
      Repo.all(
        from m in ApprovalMessage,
          join: p in Principal,
          on: p.id == m.principal_id,
          where: m.version_id in ^ids,
          distinct: true,
          select: {m.version_id, p.handle}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Map.new(versions, fn v ->
      {v.id, %{asked: Enum.sort(asked[v.id] || []), error: v.approval_error}}
    end)
  end

  @doc """
  The version's approval was settled: `approved`, `declined`, `superseded`
  (another version went live) or `merged_live`, by `principal_id` (or nil).
  Every message that asked about it is edited to say so, by a job enqueued in
  the caller's transaction.
  """
  def closed(%Version{} = v, outcome, principal_id)
      when outcome in ~w(approved declined superseded merged_live) do
    Jobs.enqueue(
      Bree.Jobs.ExtensionApprovalClosed.new(%{
        org_id: v.org_id,
        version_id: v.id,
        outcome: outcome,
        principal_id: principal_id,
        at: DateTime.to_unix(DateTime.utc_now())
      })
    )

    :ok
  end

  @doc "Edits the version's open approval messages to show how it was settled. Returns what's left open."
  def close_messages(version_id, outcome, principal_id, at) do
    v = Repo.get!(Version, version_id)
    ext = Repo.get!(Extension, v.extension_id)

    by =
      principal_id &&
        Repo.one(
          from p in Principal, where: p.id == ^principal_id, select: coalesce(p.name, p.handle)
        )

    outcome_text = outcome_text(outcome, ext, by, at)

    Repo.all(
      from m in ApprovalMessage, where: m.version_id == ^version_id and is_nil(m.closed_at)
    )
    |> Enum.reject(&close_message(&1, v, ext, outcome_text))
  end

  defp close_message(m, v, ext, outcome_text) do
    meta = [org_id: v.org_id, extension: ext.name, version_id: v.id, team_id: m.team_id]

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
          text: m.text <> "\n" <> outcome_text,
          blocks: [
            section(m.text),
            %{type: "context", elements: [%{type: "mrkdwn", text: outcome_text}]}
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

  defp outcome_text(outcome, ext, by, at) do
    when_ = "<!date^#{at}^{date_short_pretty} at {time}|#{DateTime.from_unix!(at)}>"
    who = if by, do: " by *#{by}*", else: ""

    case outcome do
      "approved" -> "Approved#{who} #{when_}. It's live."
      "declined" -> "Declined#{who} #{when_}. It won't run."
      "superseded" -> "No longer waiting: another version of *#{ext.name}* went live #{when_}."
      "merged_live" -> "Went live #{when_} without an approval: it asks for nothing new."
    end
  end

  @doc "Whether a Slack action is an approval button."
  def ours?(%{"action_id" => "bree_ext_version:" <> _}), do: true
  def ours?(_), do: false

  @doc """
  An owner clicked Approve or Decline. The message itself shows the outcome
  once it's edited; only a refusal gets a reply.
  """
  def click(%Connection{} = connection, payload, %{"action_id" => "bree_ext_version:" <> rest}) do
    [decision, version_id] = String.split(rest, ":", parts: 2)
    user = get_in(payload, ["user", "id"])

    Repo.with_org(connection.org_id, fn ->
      with {:ok, %Principal{role: "owner", kind: "human"} = owner} <-
             Slack.principal_for(connection, user),
           org = Repo.get!(Organization, connection.org_id),
           scope = Scope.new(org, owner) do
        result =
          case decision do
            "approve" -> Bree.Extensions.approve(scope, version_id)
            "decline" -> Bree.Extensions.decline(scope, version_id)
          end

        reply(connection, payload, result, decision)
      else
        _ -> reply(connection, payload, {:error, :not_an_owner}, decision)
      end
    end)
  end

  defp reply(connection, payload, result, decision) do
    Logger.info("extension version #{decision} by click: #{inspect(elem(result, 0))}",
      org_id: connection.org_id
    )

    text =
      case result do
        {:ok, _} -> nil
        {:error, {:not_pending, s}} -> "That version is already #{s}."
        {:error, :not_an_owner} -> "Only an owner can decide this, as themselves."
        {:error, e} -> "That didn't work: #{inspect(e)}"
      end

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

    :ok
  end
end
