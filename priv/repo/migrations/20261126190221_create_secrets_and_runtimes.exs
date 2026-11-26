defmodule Bree.Repo.Migrations.CreateSecretsAndRuntimes do
  use Ecto.Migration

  # ADR 0012: each organization's data key (wrapped by the install keyring), its
  # encrypted secrets, and its Substrate runtime.

  def change do
    create table(:org_keys, primary_key: false) do
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :keyring, :string, null: false
      add :wrapped_key, :binary, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create table(:secrets, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :name, :string, null: false
      add :kind, :string, null: false
      add :ciphertext, :binary, null: false
      add :set_by_id, references(:principals, type: :uuid, with: [org_id: :org_id]), null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:secrets, [:org_id, :name])

    create table(:org_runtimes, primary_key: false) do
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :status, :string, null: false
      add :template, :string
      add :spec_digest, :string
      add :error, :text
      timestamps(type: :utc_datetime_usec)
    end

    for table <- ~w(org_keys secrets org_runtimes) do
      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY",
              "ALTER TABLE #{table} DISABLE ROW LEVEL SECURITY"

      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY",
              "ALTER TABLE #{table} NO FORCE ROW LEVEL SECURITY"

      execute """
              CREATE POLICY org_isolation ON #{table}
                USING (bree_system() OR org_id = bree_org())
                WITH CHECK (bree_system() OR org_id = bree_org())
              """,
              "DROP POLICY org_isolation ON #{table}"
    end
  end
end
