defmodule Bree.Repo.Migrations.TasksNameTheirRepository do
  use Ecto.Migration

  # ADR 0019: every task works in one repository, in an environment its
  # `.bree/` defines (or the generic one), and builds belong to a repository's
  # environment at a commit. Organizations no longer name environments.

  def up do
    execute "SET LOCAL bree.system = 'on'"
    execute "DELETE FROM tasks"
    execute "UPDATE agents SET status = 'deleted' WHERE kind = 'task'"

    execute """
    UPDATE turns SET status = 'cancelled'
    WHERE status IN ('queued', 'running')
      AND agent_id IN (SELECT id FROM agents WHERE kind = 'task')
    """

    alter table(:tasks) do
      remove :environment_id
    end

    alter table(:environments) do
      remove :build_id
    end

    execute "DELETE FROM environment_builds"

    alter table(:environment_builds) do
      remove :environment_id
      add :environment, :string, null: false
    end

    drop table(:environments)

    alter table(:environment_builds) do
      modify :repository_id,
             references(:git_repositories, type: :uuid, with: [org_id: :org_id]),
             null: false,
             from:
               references(:git_repositories,
                 type: :uuid,
                 with: [org_id: :org_id],
                 on_delete: :nilify_all
               )
    end

    execute "ALTER TABLE environment_builds ALTER COLUMN ref SET NOT NULL"
    execute "ALTER TABLE environment_builds ALTER COLUMN commit SET NOT NULL"

    create index(:environment_builds, [:org_id, :repository_id, :environment, :tree])

    alter table(:tasks) do
      add :environment, :string
      add :build_id, references(:environment_builds, type: :uuid, with: [org_id: :org_id])
      add :branch, :string
      add :pull_request, :integer
      add :pull_request_url, :string
    end

    alter table(:tasks) do
      modify :repository_id,
             references(:git_repositories, type: :uuid, with: [org_id: :org_id]),
             null: false,
             from:
               references(:git_repositories,
                 type: :uuid,
                 with: [org_id: :org_id],
                 on_delete: :nilify_all
               )
    end

    execute "ALTER TABLE tasks ALTER COLUMN ref SET NOT NULL"
    execute "ALTER TABLE tasks ALTER COLUMN commit SET NOT NULL"

    create index(:tasks, [:org_id, :repository_id, :branch])
    create index(:tasks, [:org_id, :repository_id, :pull_request])

    alter table(:messages) do
      add :reply_to_id,
          references(:conversations,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: {:nilify, [:reply_to_id]}
          )
    end
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
