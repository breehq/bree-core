defmodule Bree.Extensions.Host do
  @moduledoc """
  An organization's extensions repository: the environment Bree builds it in,
  and the head of its default branch, which is what deploys. One per
  organization.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "extension_hosts" do
    field :org_id, :binary_id
    field :repository_id, :binary_id
    field :environment, :string
    field :head_commit, :string
    field :head_contents, :string
    # The member who pushed or merged the head, when a person did.
    field :head_pushed_by_id, :binary_id
    field :deployed_build_id, :binary_id
    field :status, :string
    field :error, :string
    field :configured_by_id, :binary_id
    timestamps()
  end

  def statuses, do: ~w(waiting deploying deployed failed)
end
