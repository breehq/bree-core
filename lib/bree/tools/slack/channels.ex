defmodule Bree.Tools.Slack.Channels do
  @moduledoc "The organization's Slack channels, to find a channel's id by its name (ADR 0024)."
  @behaviour Bree.Tools.Tool

  @impl true
  def name, do: "slack_channels"

  @impl true
  def description,
    do:
      "Slack channels: lists the channels of the organization's Slack workspace: each one's name, id (C…), whether it's private, and whether Bree is in it (bree_member; Bree must be invited to a channel to post or listen there). Use it to turn a name like #pr-reviews into the id an extension's permissions.slack and ctx.slack calls need. Private channels are listed only when the person you act for is in them."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "name" => %{
          "type" => "string",
          "description" =>
            "Only channels whose name contains this, ignoring case and a leading #."
        }
      }
    }

  @impl true
  def catalog,
    do: %{
      section: :slack,
      when: "To turn a Slack channel's name into its id, or check whether Bree is in a channel.",
      keywords: ["channel", "channel id", "invite", "post"],
      needs: [:slack],
      cli: ["bree slack channels"],
      api: ["GET /api/v0/slack/channels"]
    }

  @impl true
  def agents, do: [:front, :task]

  @impl true
  def call(ctx, args) do
    scope = %Bree.Scope{org: ctx.org, principal: ctx.principal}

    case Bree.Slack.Channels.list(scope, name: args["name"]) do
      {:ok, channels} ->
        {:ok, %{"channels" => channels}}

      {:error, {:no_workspace, message}} ->
        {:error, message}

      {:error, message} ->
        {:error, message}
    end
  end
end
