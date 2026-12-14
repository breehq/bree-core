defmodule Bree.TestTools.InRepository do
  @moduledoc "A test tool for task agents whose task works in acme/api."
  @behaviour Bree.Tools.Tool

  @impl true
  def name, do: "in_repository"
  @impl true
  def description, do: "Only in acme/api."
  @impl true
  def input_schema, do: %{"type" => "object"}
  @impl true
  def catalog, do: %{section: :help, when: "In tests."}
  @impl true
  def agents, do: [:task]
  @impl true
  def available?(%{repository: repo}), do: repo != nil and repo.path == "acme/api"
  @impl true
  def call(_ctx, _args), do: {:ok, "ok"}
end
