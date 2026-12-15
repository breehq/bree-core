defmodule Bree.Git.Repository do
  @moduledoc """
  A repository an organization works in, keyed by the provider's own id so
  renames don't break it (ADR 0017). `status` is `active`, or `removed` once
  the provider says the app can't reach it (ADR 0036).
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "git_repositories" do
    field :org_id, :binary_id
    field :connection_id, :binary_id
    field :provider, :string
    field :host, :string
    field :external_id, :string
    field :path, :string
    field :default_branch, :string
    field :push_branches, {:array, :string}, default: ["bree/*"]
    field :status, :string, default: "active"
    timestamps()
  end
end
