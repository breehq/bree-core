defmodule Bree.Extensions.Version do
  @moduledoc """
  One build of an extension, identified by its digest, with the manifest it
  described and the permissions it needs. `origin` is `url` for a worker
  registered by URL, or `build` for one Bree built from the organization's
  extensions repository (`build_id`), which runs in a worker of its own.
  `approval_error` says why no owner could be asked to approve it.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "extension_versions" do
    field :org_id, :binary_id
    field :extension_id, :binary_id
    field :digest, :string
    field :origin, :string
    field :worker_url, :string
    field :worker_secret, :binary, redact: true
    field :build_id, :binary_id
    field :manifest, :map
    field :permissions, :map
    field :status, :string
    field :registered_by_id, :binary_id
    field :approved_by_id, :binary_id
    field :approved_at, :utc_datetime_usec
    field :merged_by_id, :binary_id
    field :approval_error, :string
    timestamps()
  end

  def statuses, do: ~w(pending active superseded declined)
end
