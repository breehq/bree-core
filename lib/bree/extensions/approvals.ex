defmodule Bree.Extensions.Approvals do
  @moduledoc """
  Asking owners to approve what a version of an extension needs (ADR 0030),
  where they are: a direct message in Slack to each owner who linked Slack,
  listing the permissions in the core's own words, with Approve and Decline.
  A click counts only from an owner, as themselves; agents can't click.
  """

  require Logger
  import Ecto.Query
  alias Bree.{Repo, Scope, Slack}
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Extensions.{Extension, Manifest, Version}
  alias Bree.Slack.{API, Connection}

  @doc "Asks the organization's owners to approve the pending version. `new` is what's new in it."
  def request(%Version{status: "pending"} = v, new) do
    with [%Connection{} = connection] <-
           Repo.all(from c in Connection, where: c.org_id == ^v.org_id and c.status == "active"),
         {:ok, token} <- Slack.bot_token(connection) do
      ext = Repo.get!(Extension, v.extension_id)
      text = text(ext, v, new)

      for %{"slack_user" => user} <- owners(v.org_id), is_binary(user) do
        API.call(token, "chat.postMessage", %{
          channel: user,
          text: text,
          blocks: [
            %{type: "section", text: %{type: "mrkdwn", text: text}},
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
        })
      end

      :ok
    else
      _ -> :ok
    end
  end

  def request(_version, _new), do: :ok

  defp text(ext, v, new) do
    lines = if new == [], do: Manifest.describe(v.permissions), else: new

    "*#{ext.name}* (an extension) wants to #{if new == [], do: "run with", else: "add"}:\n" <>
      Enum.map_join(lines, "\n", fn {area, detail} -> "• #{area}: #{detail}" end) <>
      "\nVersion #{String.slice(v.digest, 0, 24)}. Approve only if you trust what it does with these."
  end

  defp owners(org_id) do
    Repo.all(
      from p in Principal, where: p.org_id == ^org_id and p.role == "owner" and p.kind == "human"
    )
    |> Enum.map(&Bree.Extensions.Actions.People.view(org_id, &1))
  end

  @doc "Whether a Slack action is an approval button."
  def ours?(%{"action_id" => "bree_ext_version:" <> _}), do: true
  def ours?(_), do: false

  @doc "An owner clicked Approve or Decline."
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
    text =
      case result do
        {:ok, _} -> if decision == "approve", do: "Approved. It's live.", else: "Declined."
        {:error, {:not_pending, s}} -> "That version is already #{s}."
        {:error, :not_an_owner} -> "Only an owner can decide this, as themselves."
        {:error, e} -> "That didn't work: #{inspect(e)}"
      end

    with {:ok, token} <- Slack.bot_token(connection),
         channel when is_binary(channel) <- get_in(payload, ["channel", "id"]) do
      API.call(token, "chat.postMessage", %{channel: channel, text: text})
    end

    Logger.info("extension version #{decision} by click: #{inspect(elem(result, 0))}",
      org_id: connection.org_id
    )

    :ok
  end
end
