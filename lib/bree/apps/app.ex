defmodule Bree.Apps.App do
  @moduledoc """
  A connected app (ADR 0039): an outside service that vouches for its own
  people. `org_id` is nil for an instance app. Its keys are `jwks` or are
  fetched from `jwks_url` and cached here.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "apps" do
    field :org_id, :binary_id
    field :name, :string
    field :jwks_url, :string
    field :jwks, :map
    field :fetched_jwks, :map
    field :jwks_fetched_at, :utc_datetime_usec
    field :jwks_tried_at, :utc_datetime_usec
    field :mcp_url, :string
    field :profiles, {:array, :string}, default: []
    field :link_email_domains, {:array, :string}, default: []
    field :disabled_at, :utc_datetime_usec
    field :created_by_id, :binary_id
    timestamps()
  end
end
