defmodule Bree.Tools.Extensions.EventSamples do
  @moduledoc "Recent real events of a type, redacted, with the paths their payloads have (ADR 0030)."
  @behaviour Bree.Tools.Tool

  @impl true
  def name, do: "event_samples"

  @impl true
  def description,
    do:
      "Event samples: recent real events of one type, as an extension receives them (envelope and payload), redacted, plus every payload path with its JSON type. Use them to write subscriptions, keys and tests."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "source" => %{"type" => "string", "description" => "github, bree, connector or slack"},
        "type" => %{"type" => "string", "description" => "the event type, such as pull_request"},
        "action" => %{"type" => "string"},
        "limit" => %{"type" => "integer", "description" => "1 to 5"}
      },
      "required" => ["source", "type"]
    }

  @impl true
  def catalog,
    do: %{
      section: :extensions,
      when: "When writing an extension's subscriptions, keys or tests against real payloads.",
      keywords: ["events", "payload", "webhook", "example", "test"],
      cli: ["bree events samples"],
      api: ["GET /api/v0/event-samples"]
    }

  @impl true
  def agents, do: [:front, :task]

  @impl true
  def call(%{principal: nil}, _),
    do: {:error, "no one has sent you work, so there is no one to look as"}

  def call(ctx, %{"source" => source, "type" => type} = args) do
    alias Bree.Extensions.Catalog

    {:ok,
     %{
       "samples" =>
         Catalog.samples(ctx.org.id, ctx.principal, source, type,
           action: args["action"],
           limit: args["limit"]
         ),
       "paths" =>
         Catalog.shape(ctx.org.id, ctx.principal, source, type)
         |> Enum.map(fn {p, t} -> "#{p}: #{t}" end)
     }}
  end
end
