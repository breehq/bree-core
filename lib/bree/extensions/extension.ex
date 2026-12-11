defmodule Bree.Extensions.Extension do
  @moduledoc "An organization's extension: its name is its identity; it acts as its own principal."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "extensions" do
    field :org_id, :binary_id
    field :name, :string
    field :principal_id, :binary_id
    field :status, :string, default: "active"
    field :paused_reason, :string
    field :active_version_id, :binary_id
    timestamps()
  end

  def statuses, do: ~w(active paused)
end
