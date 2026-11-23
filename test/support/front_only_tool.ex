defmodule Bree.TestTools.FrontOnly do
  @moduledoc "A test tool offered only to front agents."
  @behaviour Bree.Tools.Tool

  @impl true
  def name, do: "front_only"

  @impl true
  def description, do: "Only for front agents."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{"title" => %{"type" => "string"}, "count" => %{"type" => "integer"}},
      "required" => ["title"]
    }

  @impl true
  def available?(agent), do: agent.kind == "front"

  @impl true
  def call(_ctx, %{"title" => "fail"}), do: {:error, "it failed"}
  def call(_ctx, %{"title" => title}), do: {:ok, "got " <> title}
end
