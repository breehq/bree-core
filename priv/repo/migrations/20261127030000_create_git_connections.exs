defmodule Bree.Repo.Migrations.CreateGitConnections do
  use Ecto.Migration

  # ADR 0017: people's provider tokens (install-level), and organizations'
  # connections and repositories.

  def change do
    create table(:user_provider_tokens, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), null: false
      add :provider, :string, null: false
      add :host, :string, null: false
      add :keyring, :string, null: false
      add :access, :binary, null: false
      add :access_expires_at, :utc_datetime_usec
      add :refresh, :binary
      add :refresh_expires_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:user_provider_tokens, [:user_id, :provider, :host])

    create table(:git_connections, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :provider, :string, null: false
      add :host, :string, null: false
      add :external_id, :string, null: false
      add :account, :string, null: false

      add :created_by_id, references(:principals, type: :uuid, with: [org_id: :org_id]),
        null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:git_connections, [:org_id, :id])
    # One organization per installation.
    create unique_index(:git_connections, [:provider, :host, :external_id])

    create table(:git_repositories, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :connection_id,
          references(:git_connections,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :provider, :string, null: false
      add :host, :string, null: false
      add :external_id, :string, null: false
      add :path, :string, null: false
      add :default_branch, :string, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:git_repositories, [:org_id, :id])
    create unique_index(:git_repositories, [:org_id, :provider, :host, :external_id])
    create unique_index(:git_repositories, [:org_id, :provider, :host, :path])

    alter table(:environment_builds) do
      add :repository_id,
          references(:git_repositories,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :nilify_all
          )

      add :ref, :string
      add :commit, :string
    end

    execute "ALTER TABLE user_provider_tokens ENABLE ROW LEVEL SECURITY",
            "ALTER TABLE user_provider_tokens DISABLE ROW LEVEL SECURITY"

    execute "ALTER TABLE user_provider_tokens FORCE ROW LEVEL SECURITY",
            "ALTER TABLE user_provider_tokens NO FORCE ROW LEVEL SECURITY"

    execute "CREATE POLICY system_only ON user_provider_tokens USING (bree_system()) WITH CHECK (bree_system())",
            "DROP POLICY system_only ON user_provider_tokens"

    for table <- ~w(git_connections git_repositories) do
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
