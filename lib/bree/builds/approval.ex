defmodule Bree.Builds.Approval do
  @moduledoc """
  An owner's approval of a secret for one environment of a repository
  (ADR 0025): every build of that environment receives it, whoever starts
  the build and whatever it builds, until the approval is revoked or the
  secret is deleted.
  """
  use Bree.Schema

  schema "environment_secret_approvals" do
    field :org_id, :binary_id
    field :repository_id, :binary_id
    field :environment, :string
    field :secret_id, :binary_id
    field :approved_by_id, :binary_id
    timestamps(updated_at: false)
  end
end
