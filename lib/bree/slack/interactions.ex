defmodule Bree.Slack.Interactions do
  @moduledoc """
  Button presses in Slack (ADR 0024). Each is enqueued as a job before Slack
  has its answer, and handled after (`Bree.Jobs.SlackAction`). A press from a
  workspace no organization connected is refused.
  """
  require Logger
  alias Bree.{Jobs, Slack}
  alias Bree.Jobs.SlackAction
  alias Bree.Slack.Connection

  @spec receive(binary) :: :ok | {:error, :malformed}
  def receive(body) do
    with %{"payload" => json} <- URI.decode_query(body),
         {:ok, %{"type" => "block_actions"} = payload} <- Jason.decode(json) do
      enqueue(payload)
    else
      {:ok, %{"type" => type}} ->
        Logger.info("slack interaction #{type} ignored")
        :ok

      _ ->
        {:error, :malformed}
    end
  end

  defp enqueue(%{"team" => %{"id" => team}} = payload) do
    case Slack.connection_for_team(team) do
      nil ->
        Logger.warning("slack interaction from a workspace no organization connected; refused",
          team_id: team
        )

      %Connection{} = connection ->
        for action <- payload["actions"] || [] do
          case (Bree.Extensions.Interactions.ours?(action) && :extension) ||
                 (Bree.Extensions.Approvals.ours?(action) && :approval) ||
                 (Bree.Network.Approvals.ours?(action) && :network) ||
                 SlackAction.for(connection, payload, action) do
            :extension -> Bree.Extensions.Interactions.receive(connection, payload, action)
            :approval -> Bree.Extensions.Approvals.click(connection, payload, action)
            :network -> Bree.Network.Approvals.click(connection, payload, action)
            nil -> Logger.info("slack action #{action["action_id"]} ignored")
            job -> Jobs.enqueue(job)
          end
        end
    end

    :ok
  end

  defp enqueue(_payload), do: {:error, :malformed}
end
