defmodule Bree.Repo.Migrations.InvitationLinks do
  use Ecto.Migration

  # An invitation's link carries a token; only its hash is kept.
  def change do
    alter table(:invitations) do
      add :token_hash, :binary
    end

    create unique_index(:invitations, [:token_hash])
  end
end
