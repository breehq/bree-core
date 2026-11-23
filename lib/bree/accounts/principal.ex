defmodule Bree.Accounts.Principal do
  @moduledoc """
  Someone who acts: a human, or Bree herself when she works autonomously.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}
  @kinds ~w(human bree)

  schema "principals" do
    field :org_id, :binary_id
    field :kind, :string
    field :handle, :string
    field :name, :string
    timestamps()
  end

  def changeset(principal, attrs) do
    principal
    |> cast(attrs, [:kind, :handle, :name])
    |> validate_required([:kind, :handle, :name])
    |> validate_inclusion(:kind, @kinds)
    |> validate_format(:handle, ~r/^[a-z0-9][a-z0-9._-]{0,62}$/)
    |> unique_constraint([:org_id, :handle])
  end
end
