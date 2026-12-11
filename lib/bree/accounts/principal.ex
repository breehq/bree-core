defmodule Bree.Accounts.Principal do
  @moduledoc """
  Someone who acts in an organization: a member, who is a user (ADR 0011), or
  Bree itself when it works autonomously.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}
  @kinds ~w(human bree extension)
  @roles ~w(owner member)

  schema "principals" do
    field :org_id, :binary_id
    field :kind, :string
    field :handle, :string
    field :name, :string
    field :user_id, :binary_id
    field :role, :string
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

  def roles, do: @roles
end
