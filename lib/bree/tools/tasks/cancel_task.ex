defmodule Bree.Tools.Tasks.CancelTask do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Tasks, as: T

  @impl true
  def name, do: "cancel_task"

  @impl true
  def description,
    do:
      "Task cancel: stops a task's work and closes it. To stop the work but keep the task, " <>
        "use stop_task."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{"task_id" => %{"type" => "string"}},
      "required" => ["task_id"]
    }

  @impl true
  def catalog,
    do: %{
      section: :tasks,
      when: "To close a task for good.",
      keywords: ["cancel", "close", "abandon", "kill"],
      cli: ["bree tasks cancel <id>"],
      api: ["POST /api/v0/tasks/:id/cancel"]
    }

  @impl true
  def agents, do: [:front]

  @impl true
  def call(ctx, %{"task_id" => id}) do
    with {:ok, principal} <- T.principal(ctx),
         {:ok, task} <- T.fetch(ctx, id),
         {:ok, task} <- Bree.Tasks.cancel(task, principal) do
      {:ok, %{task_id: task.id, status: task.status}}
    end
  end
end
