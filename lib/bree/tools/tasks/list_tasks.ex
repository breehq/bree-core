defmodule Bree.Tools.Tasks.ListTasks do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Tasks, as: T

  @impl true
  def name, do: "list_tasks"

  @impl true
  def description,
    do:
      "Lists the tasks the person you're acting for can see, newest activity first: this " <>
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
  def agents, do: [:front]

  @impl true
  def call(ctx, args) do
    with {:ok, principal} <- T.principal(ctx),
         {:ok, filters} <- filters(ctx, args) do
      tasks = Bree.Tasks.visible(ctx.org.id, principal, ctx.agent.conversation_id, filters)
      {:ok, %{tasks: Enum.map(tasks, &Bree.Tasks.summary(&1, ctx.agent.conversation_id))}}
    end
  end

  defp filters(ctx, args) do
    base =
      %{branch: args["branch"], pull_request: args["pull_request"], status: args["status"]}
      |> Map.reject(fn {_, v} -> v in [nil, ""] end)

    case args["repository"] do
      path when is_binary(path) and path != "" ->
        case Bree.Git.get_repository(ctx.org.id, path) do
          {:ok, repo} -> {:ok, Map.put(base, :repository_id, repo.id)}
          {:error, _} -> {:error, "the organization has no repository #{path}"}
        end

      _ ->
        {:ok, base}
    end
  end
end
