defmodule Bree.Git.Connection do
  @moduledoc """
  A provider account or group connected to an organization (ADR 0017): on
  GitHub, an app installation. `status` is `active`, `suspended` (the
  installation was suspended) or `removed` (the app was uninstalled), as the
  provider's deliveries say (ADR 0036).
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "git_connections" do
    field :org_id, :binary_id
    field :provider, :string
    field :host, :string
    field :external_id, :string
    field :account, :string
    field :created_by_id, :binary_id
    field :status, :string, default: "active"
    timestamps()
  end
end
