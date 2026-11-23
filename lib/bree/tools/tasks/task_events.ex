defmodule Bree.Tools.Tasks.TaskEvents do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Tasks, as: T

  @impl true
  def name, do: "task_events"

  @impl true
  def description,
    do:
      "What a task agent has been doing: its messages, tool calls and turns, after `cursor`. " <>
        "Pass the returned cursor next time to see only what's new."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{"task_id" => %{"type" => "string"}, "cursor" => %{"type" => "integer"}},
      "required" => ["task_id"]
    }

  @impl true
  def available?(agent), do: T.front?(agent)

  @impl true
  def call(ctx, %{"task_id" => id} = args) do
    with {:ok, task} <- T.fetch(ctx, id) do
      progress = Bree.Tasks.progress(task, max(args["cursor"] || 0, 0))

      {:ok,
       %{task_id: task.id, status: task.status, cursor: progress.cursor, events: progress.lines}}
    end
  end
end
