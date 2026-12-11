defmodule Bree.Tools.Extensions.Guide do
  @moduledoc "How to write an extension (ADR 0030), for agents asked to build one."
  @behaviour Bree.Tools.Tool

  @external_resource "priv/extensions/guide.md"
  @guide File.read!("priv/extensions/guide.md")

  @impl true
  def name, do: "extension_guide"

  @impl true
  def description,
    do:
      "How to write a Bree extension: code that programs Bree's workflow on events (pull requests, CI, issues, schedules) and gives agents tools. Read this before building or changing one."

  @impl true
  def input_schema, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def agents, do: [:front, :task]

  @impl true
  def call(_ctx, _args), do: {:ok, @guide}
end
