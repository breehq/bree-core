defmodule Bree.Tools.Tasks.TaskStatus do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Tasks, as: T

  @impl true
  def name, do: "task_status"

  @impl true
  def description,
    do:
      "Task status: a task's status and the task agent's latest output. Without task_id, lists this conversation's tasks."

  @impl true
  def input_schema,
    do: %{"type" => "object", "properties" => %{"task_id" => %{"type" => "string"}}}

  @impl true
  def catalog,
    do: %{
      section: :tasks,
      when: "When someone asks how a task is going.",
      keywords: ["status", "progress", "result", "how is it going"],
      cli: ["bree tasks show <id>"],
      api: ["GET /api/v0/tasks/:id"]
    }

  @impl true
  def agents, do: [:front]

  @impl true
  def call(ctx, %{"task_id" => id}) do
    with {:ok, task} <- T.fetch(ctx, id), do: {:ok, Bree.Tasks.status(task)}
  end

  def call(ctx, _args) do
    tasks = Bree.Tasks.list(ctx.agent.conversation_id)
    {:ok, %{tasks: Enum.map(tasks, &%{task_id: &1.id, title: &1.title, status: &1.status})}}
  end
end
