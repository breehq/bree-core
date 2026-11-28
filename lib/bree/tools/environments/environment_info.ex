defmodule Bree.Tools.Environments.EnvironmentInfo do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Environments, as: E

  @impl true
  def name, do: "environment_info"

  @impl true
  def description,
    do:
      "What your sandbox was built from, what your task's branch defines now and whether that's the same build, " <>
        "and the builds you asked for, with their status."

  @impl true
  def input_schema, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def agents, do: [:task]

  @impl true
  def call(ctx, _args) do
    with {:ok, task} <- E.task(ctx), do: {:ok, Bree.Tasks.environment(task, branch: true)}
  end
end
