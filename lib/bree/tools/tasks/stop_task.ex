defmodule Bree.Tools.Tasks.StopTask do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Tasks, as: T

  @impl true
  def name, do: "stop_task"

  @impl true
  def description,
    do:
      "Stops a task's work in progress and drops messages it hasn't taken in. The task " <>
        "stays open: message it to continue."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{"task_id" => %{"type" => "string"}},
      "required" => ["task_id"]
    }

  @impl true
  def agents, do: [:front]

  @impl true
  def call(ctx, %{"task_id" => id}) do
    with {:ok, principal} <- T.principal(ctx),
         {:ok, task} <- T.fetch(ctx, id),
         {:ok, task} <- Bree.Tasks.stop(task, principal) do
      {:ok, %{task_id: task.id, status: task.status}}
    end
  end
end
