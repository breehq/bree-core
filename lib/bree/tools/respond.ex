defmodule Bree.Tools.Respond do
  @moduledoc "How a short-lived agent gives its one answer to the extension that ran it (ADR 0030)."
  @behaviour Bree.Tools.Tool

  @impl true
  def name, do: "respond"

  @impl true
  def description,
    do:
      "Answer: give your answer, once, when you've decided. `answer` must match the JSON Schema in your instructions."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{"answer" => %{"type" => "object"}},
      "required" => ["answer"]
    }

  @impl true
  def catalog,
    do: %{
      section: :answers,
      when: "When an extension asked you for one judgment and you've decided.",
      keywords: ["answer", "judgment", "decide", "finish", "done"],
      always_load: true
    }

  @impl true
  def agents, do: [:run]

  @impl true
  def call(ctx, %{"answer" => answer}) do
    case Bree.Extensions.AgentRuns.answer(ctx.agent, answer) do
      :ok -> {:ok, "Answer recorded. You're done: stop now."}
      {:error, message} -> {:error, message}
    end
  end
end
