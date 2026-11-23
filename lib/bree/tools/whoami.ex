defmodule Bree.Tools.Whoami do
  @moduledoc "Tells the calling agent who it is."
  @behaviour Bree.Tools.Tool

  @impl true
  def name, do: "whoami"

  @impl true
  def description, do: "Returns this agent's kind and ID."

  @impl true
  def input_schema, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def available?(_agent), do: true

  @impl true
  def call(ctx, _args), do: {:ok, %{kind: ctx.agent.kind, id: ctx.agent.id}}
end
