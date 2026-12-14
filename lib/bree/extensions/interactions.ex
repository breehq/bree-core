defmodule Bree.Extensions.Interactions do
  @moduledoc """
  Clicks on extensions' Slack buttons (ADR 0030): each is an `interaction`
  delivery for the workflow instance that posted the button, carrying the person who
  clicked (when they've linked Slack and are a member) and the button's
  intent, if it has one. Acting on the intent for the person is checked when
  the handler asks (`Bree.Extensions.Actions`).
  """

  require Logger
  alias Bree.{Repo, Slack}
  alias Bree.Extensions.{Deliveries, Intent, Router}
  alias Bree.Slack.Connection

  @doc "Whether a Slack action is on an extension's button."
  def ours?(%{"action_id" => "bree_ext:" <> _}), do: true
  def ours?(_), do: false

  @doc "Delivers a click to the workflow instance that posted the button."
  def receive(
        %Connection{} = connection,
        payload,
        %{"action_id" => "bree_ext:" <> intent_id} = action
      ) do
    Repo.with_org(connection.org_id, fn ->
      with {:ok, id} <- Ecto.UUID.cast(intent_id),
           %Intent{} = intent <- Repo.get(Intent, id),
           %Bree.Extensions.WorkflowInstance{status: status} when status != "done" <-
             Repo.get(Bree.Extensions.WorkflowInstance, intent.workflow_instance_id) do
        slack_user = get_in(payload, ["user", "id"])

        person =
          case Slack.principal_for(connection, slack_user) do
            {:ok, p} ->
              %{
                "handle" => p.handle,
                "name" => p.name,
                "member" => true,
                "slack_user" => slack_user,
                "principal_id" => p.id
              }

            _ ->
              nil
          end

        event =
          Bree.Events.synthetic("bree", "slack.interaction", %{
            "button" => intent.button,
            "label" => intent.label,
            "value" => action["value"],
            "person" => person && Map.delete(person, "principal_id"),
            "slack_user" => slack_user,
            "channel" => get_in(payload, ["channel", "id"]),
            "ts" =>
              get_in(payload, ["message", "ts"]) || get_in(payload, ["container", "message_ts"]),
            "intent" =>
              intent.action &&
                %{
                  "id" => intent.id,
                  "action" => intent.action,
                  "arguments" => intent.arguments,
                  "used" => intent.used_at != nil
                },
            "confirmed" => intent.action != nil
          })

        Repo.transact(fn ->
          Router.insert_delivery(
            %{
              id: intent.workflow_instance_id,
              org_id: intent.org_id,
              extension_id: intent.extension_id
            },
            %{
              kind: "interaction",
              dedupe: "click:#{intent.id}:#{action["action_ts"]}",
              payload: %{"event" => event, "principal_id" => person && person["principal_id"]}
            }
          )

          Deliveries.wake_id(intent.org_id, intent.workflow_instance_id)
          {:ok, :ok}
        end)

        Logger.info("extension button clicked",
          org_id: intent.org_id,
          instance: intent.workflow_instance_id,
          button: intent.button
        )

        :ok
      else
        _ ->
          Logger.info("a click on an extension button whose workflow instance is gone; ignored")
      end
    end)
  end
end
