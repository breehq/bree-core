defmodule Bree.Slack.Interactions do
  @moduledoc """
  Button presses in Slack (ADR 0024). Each is checked for the person who
  pressed it, as a principal: they must have linked their Slack account, be a
  member, and be able to see the task. Handled after Slack has its answer.
  """
  require Logger
  alias Bree.{Repo, Slack, Tasks}
  alias Bree.Slack.{API, Connection, Threads}

  @spec receive(binary) :: :ok | {:error, :malformed}
  def receive(body) do
    with %{"payload" => json} <- URI.decode_query(body),
         {:ok, %{"type" => "block_actions"} = payload} <- Jason.decode(json) do
      Task.Supervisor.start_child(Bree.Slack.TaskSupervisor, fn -> handle(payload) end)
      :ok
    else
      {:ok, %{"type" => type}} ->
        Logger.info("slack interaction #{type} ignored")
        :ok

      _ ->
        {:error, :malformed}
    end
  end

  defp handle(%{"team" => %{"id" => team}, "user" => %{"id" => user}} = payload) do
    case Slack.connection_for_team(team) do
      nil ->
        Logger.warning("slack interaction from a workspace no organization connected; refused",
          team_id: team
        )

      %Connection{} = connection ->
        Repo.put_org(connection.org_id)
        Logger.metadata(org_id: connection.org_id, team_id: team)
        for action <- payload["actions"] || [], do: act(connection, user, action, payload)
    end
  end

  defp act(connection, user, %{"action_id" => id, "value" => task_id}, payload)
       when id in ["task_stop", "task_cancel"] do
    with {:ok, principal} <- Slack.principal_for(connection, user) |> principal(),
         {:ok, task} <- Tasks.get(connection.org_id, task_id),
         thread = Threads.for_conversation(task.conversation_id),
         true <-
           Tasks.visible?(task, principal, thread && thread.conversation_id) || {:error, :hidden} do
      Logger.info("slack button #{id} pressed", principal_id: principal.id, task_id: task.id)

      case id do
        "task_stop" -> Tasks.stop(task, principal)
        "task_cancel" -> Tasks.cancel(task, principal)
      end
    else
      {:error, reason} -> tell(payload, refusal(reason))
    end
  end

  defp act(_connection, _user, action, _payload),
    do: Logger.info("slack action #{action["action_id"]} ignored")

  defp principal({:ok, p}), do: {:ok, p}
  defp principal(:unlinked), do: {:error, :unlinked}
  defp principal(:not_member), do: {:error, :not_member}

  defp refusal(:unlinked),
    do: "Link your Slack account to Bree first: mention me and I'll send you the link."

  defp refusal(:not_member), do: "You aren't a member of this organization in Bree."
  defp refusal(:hidden), do: "You can't see that task."
  defp refusal(_), do: "That task is gone."

  # Only the person who pressed the button sees this.
  defp tell(%{"response_url" => "https://hooks.slack.com/" <> _ = url}, text) do
    case API.respond(url, %{response_type: "ephemeral", replace_original: false, text: text}) do
      :ok -> :ok
      {:error, e} -> Logger.warning("answering a slack button failed: #{e}")
    end
  end

  defp tell(_payload, _text), do: :ok
end
