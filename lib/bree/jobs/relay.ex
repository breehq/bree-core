defmodule Bree.Jobs.Relay do
  @moduledoc """
  Tells the conversations waiting on a task what happened to it (ADR 0020):
  how a run ended, or that a message never reached its agent. One per run or
  message, owed from the transaction that recorded it.
  """
  use Oban.Worker,
    queue: :events,
    max_attempts: 10,
    unique: [period: :infinity, keys: [:task_id, :run_id, :message_id]]

  alias Bree.{Jobs, Repo, Tasks}
  alias Bree.Agents.Run
  alias Bree.Conversations.Message

  def for_run(%Tasks.Task{} = task, %Run{} = run),
    do: new(%{org_id: task.org_id, task_id: task.id, run_id: run.id})

  def for_message(%Tasks.Task{} = task, %Message{} = message),
    do: new(%{org_id: task.org_id, task_id: task.id, message_id: message.id})

  @impl true
  def perform(%Oban.Job{args: args} = job) do
    Jobs.in_org(job, fn ->
      task = Repo.get!(Tasks.Task, args["task_id"])

      case args do
        %{"run_id" => id} -> Tasks.relay_run(task, Repo.get!(Run, id))
        %{"message_id" => id} -> Tasks.relay_failure(task, Repo.get!(Message, id))
      end
    end)
  end
end
