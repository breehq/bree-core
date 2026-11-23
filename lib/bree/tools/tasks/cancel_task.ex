defmodule Bree.Tools.Tasks.CancelTask do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Tasks, as: T

  @impl true
  def name, do: "cancel_task"

  @impl true
  def description, do: "Cancels a task: stops its running turn and drops anything queued."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{"task_id" => %{"type" => "string"}},
      "required" => ["task_id"]
    }

  @impl true
  def available?(agent), do: T.front?(agent)

  @impl true
  def call(ctx, %{"task_id" => id}) do
    with {:ok, principal} <- T.principal(ctx),
         {:ok, task} <- T.fetch(ctx, id),
         {:ok, task} <- Bree.Tasks.cancel(task, principal) do
      {:ok, %{task_id: task.id, status: task.status}}
    end
  end
end
