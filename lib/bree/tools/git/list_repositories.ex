defmodule Bree.Tools.Git.ListRepositories do
  @moduledoc false
  @behaviour Bree.Tools.Tool

  @impl true
  def name, do: "list_repositories"

  @impl true
  def description, do: "Lists the organization's repositories: the ones tasks can work in."

  @impl true
  def input_schema, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def agents, do: [:front]

  @impl true
  def call(ctx, _args) do
    repos = Bree.Git.list_repositories(ctx.org.id)

    {:ok,
     %{
       repositories:
         Enum.map(
           repos,
           &%{repository: &1.path, host: &1.host, default_branch: &1.default_branch}
         )
     }}
  end
end
