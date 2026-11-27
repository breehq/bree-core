defmodule Bree.Tools.Tasks.MessageTask do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Tasks, as: T

  @impl true
  def name, do: "message_task"

  @impl true
  def description,
    do:
      "Sends a message to a task's agent: to change or add to what it's doing, or to " <>
        "continue a finished task with its context. It runs after the task agent's current " <>
        "turn ends, and its outcome is reported to this conversation."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{"task_id" => %{"type" => "string"}, "message" => %{"type" => "string"}},
      "required" => ["task_id", "message"]
    }

  @impl true
  def agents, do: [:front]

  @impl true
  def call(ctx, %{"task_id" => id, "message" => message}) do
    with {:ok, principal} <- T.principal(ctx),
         {:ok, task} <- T.fetch(ctx, id) do
      case Bree.Tasks.message(task, principal, message, "front_agent", ctx.agent.conversation_id) do
        {:ok, %{turn: turn}} -> {:ok, %{task_id: task.id, queued_turn: turn.id}}
        {:error, :cancelled} -> {:error, "the task was cancelled"}
        {:error, e} -> {:error, T.errors(e)}
      end
    end
  end
end
