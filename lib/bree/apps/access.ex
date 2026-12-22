defmodule Bree.Apps.Access do
  @moduledoc "An app turned on in an organization, with the organization's three tool lists."
  use Bree.Schema

  schema "app_accesses" do
    field :org_id, :binary_id
    field :app_id, :binary_id
    field :tools, {:array, :string}, default: []
    field :tools_without_asking, {:array, :string}, default: []
    field :unattended_tools, {:array, :string}, default: []
    field :enabled_by_id, :binary_id
    field :enabled_at, :utc_datetime_usec
    timestamps()
  end
end
