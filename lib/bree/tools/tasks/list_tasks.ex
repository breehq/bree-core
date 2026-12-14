defmodule Bree.Tools.Tasks.ListTasks do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Tasks, as: T

  @impl true
  def name, do: "list_tasks"

  @impl true
  def description,
    do:
      "Tasks: lists the tasks the person you're acting for can see, newest activity first: this " <>
        "conversation's, and those in repositories they can read. Each says where it works, " <>
        "who asked, whether it's from this conversation and its latest result, so you can " <>
        "decide whether to continue one with message_task or start a new one."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "repository" => %{"type" => "string", "description" => "owner/name"},
        "branch" => %{"type" => "string"},
        "pull_request" => %{"type" => "integer"},
        "status" => %{"type" => "string", "enum" => Bree.Tasks.Task.statuses()}
      }
    }

  @impl true
  def catalog,
    do: %{
      section: :tasks,
      when: "Before starting a task, to find one that could continue the work.",
      keywords: ["tasks", "open tasks", "work in progress"],
      always_load: true,
      cli: ["bree tasks list"],
      api: ["GET /api/v0/tasks"]
    }

  @impl true
  def agents, do: [:front]

  @impl true
  def call(ctx, args) do
    with {:ok, principal} <- T.principal(ctx),
         {:ok, filters} <- Bree.Tasks.filters(ctx.org.id, args) do
      tasks = Bree.Tasks.visible(ctx.org.id, principal, ctx.agent.conversation_id, filters)
      {:ok, %{tasks: Enum.map(tasks, &Bree.Tasks.summary(&1, ctx.agent.conversation_id))}}
    end
  end
end
