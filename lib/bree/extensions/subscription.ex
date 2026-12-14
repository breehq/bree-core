defmodule Bree.Extensions.Subscription do
  @moduledoc "A subscription of an extension's version, compiled from its manifest for the router."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "extension_subscriptions" do
    field :org_id, :binary_id
    field :extension_id, :binary_id
    field :version_id, :binary_id
    field :subscription, :string
    field :workflow_instance_type, :string
    field :source, :string
    field :type, :string
    field :actions, {:array, :string}
    field :connector, :string
    field :where, :map, default: %{}
    field :key, :string
    field :start, :boolean, default: false
    field :non_members, :boolean, default: false
  end
end
