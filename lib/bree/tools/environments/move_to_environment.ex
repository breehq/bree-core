defmodule Bree.Tools.Environments.MoveToEnvironment do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Environments, as: E

  @impl true
  def name, do: "move_to_environment"

  @impl true
  def description,
    do:
      "Environment move: moves you into a new sandbox of a ready build when your current work ends. Your session comes with you, " <>
        "and so do the repository (with unpushed commits and the index) and every tracked file as it is. Files git " <>
        "doesn't track or ignores come only if you list them in carry. Processes don't move. Finish what you're " <>
        "doing and end your turn after calling this; the core messages you in the new sandbox."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "build_id" => %{"type" => "string"},
        "carry" => %{"type" => "array", "items" => %{"type" => "string"}}
      },
      "required" => ["build_id"]
    }

  @impl true
  def catalog,
    do: %{
      section: :environments,
      when: "When a build you asked for is ready, to work in it.",
      keywords: ["environment", "switch", "move", "new sandbox", "rebuild"]
    }

  @impl true
  def agents, do: [:task]

  @impl true
  def call(ctx, %{"build_id" => id} = args) do
    with {:ok, task, principal} <- E.task_and_principal(ctx),
         {:ok, carry} <- E.carry(args),
         {:ok, build} <- Bree.Workspaces.request_move(task, principal, id, carry) do
      {:ok,
       "You'll move into a sandbox of build #{build.id} (#{build.environment}) when this turn ends. End it now."}
    end
  end

  def call(_ctx, _args), do: {:error, "build_id is required"}
end
