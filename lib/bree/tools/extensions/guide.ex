defmodule Bree.Tools.Extensions.Guide do
  @moduledoc "How to write an extension (ADR 0030), for agents asked to build one."
  @behaviour Bree.Tools.Tool

  @external_resource "priv/skills/write-an-extension/references/guide.md"
  @guide File.read!("priv/skills/write-an-extension/references/guide.md")

  @impl true
  def name, do: "extension_guide"

  @impl true
  def description,
    do:
      "Extension guide: how to write a Bree extension: code that programs Bree's workflow on events (pull requests, CI, issues, schedules) and gives agents tools. Read this before building or changing one."

  @impl true
  def input_schema, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def catalog,
    do: %{
      section: :extensions,
      when: "Before writing or changing an extension, or when asked to automate a team workflow.",
      keywords: ["automate", "workflow", "sdk", "typescript", "webhook", "schedule", "write"]
    }

  @impl true
  def agents, do: [:front, :task]

  @impl true
  def call(_ctx, _args), do: {:ok, @guide}
end
