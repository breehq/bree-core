defmodule Bree.Tools.Whoami do
  @moduledoc "Tells the calling agent who it is."
  @behaviour Bree.Tools.Tool

  @impl true
  def name, do: "whoami"

  @impl true
  def description, do: "Who am I: this agent's kind (front or task) and ID."

  @impl true
  def plain_description, do: "Who am I: this agent's kind and ID."

  @impl true
  def input_schema, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def catalog,
    do: %{
      section: :help,
      when: "To check whether you're a front or a task agent before you act.",
      keywords: ["who am i", "identity", "agent kind"],
      always_load: true
    }

  @impl true
  def agents, do: [:front, :task]

  @impl true
  def call(ctx, _args), do: {:ok, %{kind: ctx.agent.kind, id: ctx.agent.id}}
end
