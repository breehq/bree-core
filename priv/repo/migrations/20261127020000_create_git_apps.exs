defmodule Bree.Repo.Migrations.CreateGitApps do
  use Ecto.Migration

  # ADR 0017. Install-level: visible to system scope only.
  @tables ~w(instance_secrets git_apps git_webhook_deliveries)

  def change do
    create table(:instance_secrets, primary_key: false) do
      add :name, :string, primary_key: true
      add :keyring, :string, null: false
      add :ciphertext, :binary, null: false
      add :set_by_id, references(:users, type: :uuid)
      timestamps(type: :utc_datetime_usec)
    end

    create table(:git_apps, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :provider, :string, null: false
      add :host, :string, null: false
      add :app_id, :string, null: false
      add :slug, :string, null: false
      add :name, :string, null: false
      add :client_id, :string, null: false
      add :owner, :string, null: false
      add :html_url, :string, null: false
      add :created_by_id, references(:users, type: :uuid), null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:git_apps, [:provider, :host])

    create table(:git_webhook_deliveries, primary_key: false) do
      add :provider, :string, primary_key: true
      add :delivery_id, :string, primary_key: true
      add :event, :string, null: false
      add :received_at, :utc_datetime_usec, null: false
    end

    for table <- @tables do
      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY",
              "ALTER TABLE #{table} DISABLE ROW LEVEL SECURITY"

      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY",
              "ALTER TABLE #{table} NO FORCE ROW LEVEL SECURITY"

      execute "CREATE POLICY system_only ON #{table} USING (bree_system()) WITH CHECK (bree_system())",
              "DROP POLICY system_only ON #{table}"
    end
  end
end
