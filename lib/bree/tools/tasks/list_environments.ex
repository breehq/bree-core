defmodule Bree.Tools.Tasks.ListEnvironments do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Tasks, as: T

  @impl true
  def name, do: "list_environments"

  @impl true
  def description,
    do:
      "Lists the organization's environments: the kinds of workspace a task can run in, " <>
        "and whether each is ready."

  @impl true
  def input_schema, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def available?(agent), do: T.front?(agent)

  @impl true
  def call(ctx, _args) do
    envs = Bree.Environments.list(ctx.org.id)
    {:ok, %{environments: Enum.map(envs, &%{name: &1.name, status: &1.status, error: &1.error})}}
  end
end
