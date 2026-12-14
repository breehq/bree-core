defmodule Bree.Network.Approvals do
  @moduledoc """
  Asking people to decide an agent's network request (ADR 0033), where they
  are: a direct message in Slack to each owner who linked Slack and, when
  members may approve it, to the person the agent acts for. It shows the exact
  hosts, the agent's reason, the task and what the agent was doing, with
  buttons to approve for the task, add to the baseline (owners' messages
  only) or decline. A click counts as the person who clicked, under the same
  rules as the API; agents can't click.
  """

  require Logger
  import Ecto.Query
  alias Bree.{Repo, Scope, Slack}
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Network.{Request, Requests}
  alias Bree.Slack.{API, Connection}

  @prefix "bree_net_req:"

  @doc "Sends the request to the people who may decide it."
  def request(%Request{status: "pending"} = r) do
    with [%Connection{} = connection] <-
           Repo.all(from c in Connection, where: c.org_id == ^r.org_id and c.status == "active"),
         {:ok, token} <- Slack.bot_token(connection) do
      for {principal, owner?} <- recipients(r),
          %{"slack_user" => user} <- [Bree.Extensions.Actions.People.view(r.org_id, principal)],
          is_binary(user) do
        API.call(token, "chat.postMessage", %{
          channel: user,
          text: "An agent asks for network access: " <> Enum.join(r.hosts, ", "),
          blocks: [
            %{type: "section", text: %{type: "mrkdwn", text: text(r)}},
            %{type: "actions", elements: buttons(r, owner?)}
          ]
        })
      end

      :ok
    else
      _ -> :ok
    end
  end

  def request(_), do: :ok

  defp recipients(r) do
    owners =
      Repo.all(
        from p in Principal,
          where: p.org_id == ^r.org_id and p.role == "owner" and p.kind == "human"
      )

    asker =
      if Requests.member_may_approve?(r.org_id, r) and
           not Enum.any?(owners, &(&1.id == r.principal_id)),
         do: [{Repo.get!(Principal, r.principal_id), false}],
         else: []

    Enum.map(owners, &{&1, true}) ++ asker
  end

  defp text(r) do
    for_ = Repo.get!(Principal, r.principal_id).name
    ctx = r.context || %{}

    where =
      case ctx do
        %{"task" => %{"title" => title}, "repository" => repo} ->
          "#{esc(for_)}'s task “#{esc(title)}” in #{esc(repo)}"

        %{"repository" => repo} when is_binary(repo) ->
          "#{esc(for_)}'s #{ctx["agent_kind"]} agent in #{esc(repo)}"

        _ ->
          "#{esc(for_)}'s #{ctx["agent_kind"] || ""} agent"
      end

    recent =
      case ctx["recent"] do
        [_ | _] = lines ->
          "\n*What it was doing:*\n```" <>
            (lines |> Enum.map_join("\n", &esc/1) |> fence()) <> "```"

        _ ->
          ""
      end

    "*An agent asks for network access* for #{where}.\n" <>
      "*Hosts:* " <>
      Enum.map_join(r.hosts, ", ", &"`#{&1}`") <>
      " (#{r.mode}, port #{Enum.join(r.ports, ", ")})\n" <>
      "*Its reason:* " <>
      esc(r.reason) <>
      recent <>
      "\nRequest #{r.id}, open until #{Calendar.strftime(r.expires_at, "%H:%M UTC")}. Approve only hosts you'd let this work reach."
  end

  defp buttons(r, owner?) do
    [
      button("Approve for this task", "approve:task", r, "primary"),
      owner? && button("Add to the baseline", "approve:baseline", r, nil),
      button("Decline", "decline", r, "danger")
    ]
    |> Enum.filter(& &1)
  end

  defp button(label, decision, r, style) do
    %{
      type: "button",
      text: %{type: "plain_text", text: label},
      action_id: @prefix <> decision <> ":" <> r.id,
      value: r.id
    }
    |> then(&if(style, do: Map.put(&1, :style, style), else: &1))
  end

  # Slack reads <, > and & as markup; agents' words mustn't become links or mentions.
  defp esc(text),
    do:
      to_string(text)
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")

  defp fence(text), do: String.replace(text, "```", "'''")

  @doc "Whether a Slack action is one of these buttons."
  def ours?(%{"action_id" => @prefix <> _}), do: true
  def ours?(_), do: false

  @doc "Someone clicked a button: decided as the person who clicked."
  def click(%Connection{} = connection, payload, %{"action_id" => @prefix <> rest}) do
    {decision, id} =
      case String.split(rest, ":") do
        ["approve", scope, id] -> {{:approve, scope}, id}
        ["decline", id] -> {:decline, id}
      end

    user = get_in(payload, ["user", "id"])

    result =
      Repo.with_org(connection.org_id, fn ->
        case Slack.principal_for(connection, user) do
          {:ok, %Principal{kind: "human"} = principal} ->
            scope = Scope.new(Repo.get!(Organization, connection.org_id), principal)

            case decision do
              {:approve, s} -> Requests.approve(scope, id, s)
              :decline -> Requests.decline(scope, id)
            end

          _ ->
            {:error, :unlinked}
        end
      end)

    reply(connection, payload, result)

    Logger.info("network request decided by click: #{inspect(elem(result, 0))}",
      org_id: connection.org_id,
      request_id: id
    )

    :ok
  end

  defp reply(connection, payload, result) do
    text =
      case result do
        {:ok, %Request{status: "approved", scope: "baseline"}} ->
          "Approved and added to the baseline. Running sandboxes get it within seconds."

        {:ok, %Request{status: "approved"}} ->
          "Approved for this task. The agent is told, and gets it within seconds."

        {:ok, %Request{status: "declined"}} ->
          "Declined. The agent is told."

        {:error, {:not_pending, s}} ->
          "That request is already #{s}."

        {:error, {:forbidden, why}} ->
          "You can't decide this one: #{why}."

        {:error, :forbidden} ->
          "You can't decide this one."

        {:error, :unlinked} ->
          "Link your Slack account to Bree first: bree slack link"

        {:error, e} ->
          "That didn't work: #{inspect(e)}"
      end

    with {:ok, token} <- Slack.bot_token(connection),
         channel when is_binary(channel) <- get_in(payload, ["channel", "id"]) do
      API.call(token, "chat.postMessage", %{channel: channel, text: text})
    end
  end
end
