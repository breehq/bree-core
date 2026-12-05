defmodule Bree.Jobs.SlackAction do
  @moduledoc """
  A button someone pressed in Slack (ADR 0024), checked for that person as a
  principal: they must have linked their Slack account, be a member, and be
  able to see the task. One per press.
  """
  use Oban.Worker,
    queue: :events,
    max_attempts: 3,
    unique: [period: :infinity, keys: [:connection_id, :slack_user, :action, :task_id, :pressed]]

  require Logger
  alias Bree.{Jobs, Repo, Slack, Tasks}
  alias Bree.Slack.{API, Connection, Threads}

  @actions ["task_stop", "task_cancel"]

  @doc "The job for one action of a `block_actions` payload from `connection`'s workspace, or nil."
  def for(%Connection{} = connection, payload, %{"action_id" => action, "value" => task_id} = a)
      when action in @actions and is_binary(task_id) do
    new(%{
      org_id: connection.org_id,
      connection_id: connection.id,
      slack_user: get_in(payload, ["user", "id"]),
      action: action,
      task_id: task_id,
      pressed: a["action_ts"],
      channel: get_in(payload, ["channel", "id"]),
      thread_ts:
        get_in(payload, ["message", "thread_ts"]) || get_in(payload, ["container", "thread_ts"])
    })
  end

  def for(_connection, _payload, _action), do: nil

  @impl true
  def perform(%Oban.Job{args: args} = job) do
    Jobs.in_org(job, fn ->
      case Repo.get(Connection, args["connection_id"]) do
        %Connection{status: "active"} = connection -> act(connection, args)
        _ -> :ok
      end
    end)
  end

  defp act(connection, %{"slack_user" => user, "action" => action, "task_id" => task_id} = args) do
    with {:ok, principal} <- Slack.principal_for(connection, user) |> principal(),
         {:ok, task} <- Tasks.get(connection.org_id, task_id),
         thread = Threads.for_conversation(task.conversation_id),
         true <-
           Tasks.visible?(task, principal, thread && thread.conversation_id) || {:error, :hidden} do
      Logger.info("slack button #{action} pressed", principal_id: principal.id, task_id: task.id)

      case action do
        "task_stop" -> Tasks.stop(task, principal)
        "task_cancel" -> Tasks.cancel(task, principal)
      end

      :ok
    else
      {:error, reason} -> tell(connection, args, refusal(reason))
    end
  end

  defp principal({:ok, p}), do: {:ok, p}
  defp principal(:unlinked), do: {:error, :unlinked}
  defp principal(:not_member), do: {:error, :not_member}

  defp refusal(:unlinked),
    do: "Link your Slack account to Bree first: mention me and I'll send you the link."

  defp refusal(:not_member), do: "You aren't a member of this organization in Bree."
  defp refusal(:hidden), do: "You can't see that task."
  defp refusal(_), do: "That task is gone."

  # Only the person who pressed the button sees this.
  defp tell(connection, %{"channel" => channel, "slack_user" => user} = args, text)
       when is_binary(channel) do
    with {:ok, token} <- Slack.bot_token(connection),
         {:ok, _} <-
           API.call_waiting(token, "chat.postEphemeral", %{
             channel: channel,
             user: user,
             thread_ts: args["thread_ts"],
             text: text
           }) do
      :ok
    else
      {:error, e} ->
        Logger.warning("answering a slack button failed: #{inspect(e)}")
        :ok
    end
  end

  defp tell(_connection, _args, _text), do: :ok
end
