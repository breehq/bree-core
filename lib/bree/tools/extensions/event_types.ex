defmodule Bree.Tools.Extensions.EventTypes do
  @moduledoc "The event types the organization receives, for writing extensions against (ADR 0030)."
  @behaviour Bree.Tools.Tool

  @impl true
  def name, do: "list_event_types"

  @impl true
  def description,
    do:
      "Event types: lists the event types this organization has received recently (source, type, actions, how many), among those you may see. Use it to find what an extension can subscribe to."

  @impl true
  def input_schema, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def catalog,
    do: %{
      section: :extensions,
      when: "To find what an extension can subscribe to.",
      keywords: ["events", "webhooks", "subscribe", "subscriptions"],
      cli: ["bree events types"],
      api: ["GET /api/v0/event-types"]
    }

  @impl true
  def agents, do: [:front, :task]

  @impl true
  def call(%{principal: nil}, _),
    do: {:error, "no one has sent you work, so there is no one to look as"}

  def call(ctx, _args),
    do: {:ok, %{"types" => Bree.Extensions.Catalog.types(ctx.org.id, ctx.principal)}}
end
