defmodule Bree.Repo.Migrations.EnvironmentSecretApprovals do
  use Ecto.Migration

  import Bree.Repo.Isolation

  def up do
    create table(:environment_secret_approvals, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :repository_id, references(:git_repositories, type: :uuid, on_delete: :delete_all),
        null: false

      add :environment, :string, null: false
      add :secret_id, references(:secrets, type: :uuid, on_delete: :delete_all), null: false
      add :approved_by_id, references(:principals, type: :uuid), null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:environment_secret_approvals, [
             :org_id,
             :repository_id,
             :environment,
             :secret_id
           ])

    org_isolated("environment_secret_approvals")
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
