defmodule Bree.Invitations.Invitation do
  @moduledoc "An invitation to join an organization, matched on a verified email."
  use Bree.Schema

  @type t :: %__MODULE__{}
  @roles ~w(owner member)

  schema "invitations" do
    field :org_id, :binary_id
    field :email, :string
    field :role, :string
    field :invited_by_id, :binary_id
    field :status, :string
    field :accepted_by_id, :binary_id
    field :expires_at, :utc_datetime_usec
    field :token_hash, :binary, redact: true
    timestamps()
  end

  def changeset(invitation, attrs) do
    invitation
    |> cast(attrs, [:email, :role])
    |> update_change(:email, &(&1 |> String.trim() |> String.downcase()))
    |> validate_required([:email, :role])
    |> validate_format(:email, ~r/^[^\s@]+@[^\s@]+\.[^\s@]+$/)
    |> validate_length(:email, max: 320)
    |> validate_inclusion(:role, @roles)
    |> unique_constraint([:org_id, :email], name: :invitations_org_id_email_index)
  end
end
