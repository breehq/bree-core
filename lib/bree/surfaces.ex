defmodule Bree.Surfaces do
  @moduledoc """
  Where conversations happen, told what the rest of the core did: Slack
  threads (ADR 0024) and issues and pull requests on GitHub (ADR 0036).
  Each surface checks whether the conversation is one of its own.
  """
  import Ecto.Query
  alias Bree.{Apps, GitHub, Repo, Slack}
  alias Bree.Conversations.Conversation

  @doc """
  The surface a conversation is on, as tool policy names it: `app:<name>` for
  a connected app's (ADR 0039), `slack`, `github`, or `api` for one started
  through the API or the CLI.
  """
  def of(org_id, conversation_id) do
    cond do
      app = app_name(org_id, conversation_id) ->
        "app:" <> app

      Repo.exists?(
        from t in Slack.Thread,
          where: t.org_id == ^org_id and t.conversation_id == ^conversation_id
      ) ->
        "slack"

      Repo.exists?(
        from t in GitHub.Thread,
          where: t.org_id == ^org_id and t.conversation_id == ^conversation_id
      ) ->
        "github"

      true ->
        "api"
    end
  end

  defp app_name(org_id, conversation_id),
    do:
      Repo.one(
        from c in Conversation,
          join: a in Apps.App,
          on: a.id == c.app_id,
          where: c.org_id == ^org_id and c.id == ^conversation_id,
          select: a.name
      )

  @doc "A front agent's run ended: its reply goes where its conversation is."
  def run_ended(agent, run) do
    Slack.Threads.run_ended(agent, run)
    GitHub.Threads.run_ended(agent, run)
  end

  @doc "A message never reached its front agent: its conversation hears why."
  def message_failed(agent, message) do
    Slack.Threads.message_failed(agent, message)
    GitHub.Threads.message_failed(agent, message)
  end

  @doc """
  A front agent in `conversation_id` started or continued a task: on GitHub,
  its status moves to the comment of the mention being answered.
  """
  def task_delegated(task, conversation_id),
    do: GitHub.Threads.task_delegated(task, conversation_id)

  @doc "A task changed: where its conversation is, its status follows."
  def task_changed(task) do
    Slack.Threads.task_changed(task)
    GitHub.Threads.task_changed(task)
  end

  @doc """
  What a task waits for changed (its build ended, an approval was asked or
  decided): mentions' comments on GitHub show it; Slack's cards follow builds
  themselves and don't show approvals.
  """
  def task_waiting_changed(nil), do: :ok

  def task_waiting_changed(task_id) when is_binary(task_id) do
    case Repo.get(Bree.Tasks.Task, task_id) do
      nil -> :ok
      task -> GitHub.Threads.task_changed(task)
    end
  end
end
