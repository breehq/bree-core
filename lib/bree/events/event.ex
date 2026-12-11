defmodule Bree.Events.Event do
  @moduledoc "One event in an organization's stream (ADR 0030): raw payload, with the envelope the core vouches for."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "events" do
    field :org_id, :binary_id
    field :seq, :integer
    field :source, :string
    field :type, :string
    field :action, :string
    field :connector, :string
    field :source_delivery_id, :string
    field :resources, :map, default: %{}
    field :repository_id, :binary_id
    field :channel, :string
    field :causation, :map, default: %{}
    field :headers, :map, default: %{}
    field :payload, :map
    field :received_at, :utc_datetime_usec
  end
end
