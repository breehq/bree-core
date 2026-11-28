defmodule Bree.Repo.Migrations.EnvironmentsByDigestAndMoves do
  use Ecto.Migration

  def change do
    alter table(:environment_builds) do
      add :digest, :string
      add :task_id, references(:tasks, type: :uuid)
    end

    execute "ALTER TABLE environment_builds ALTER COLUMN ref DROP NOT NULL",
            "ALTER TABLE environment_builds ALTER COLUMN ref SET NOT NULL"

    create index(:environment_builds, [:org_id, :repository_id, :environment, :digest])
    create index(:environment_builds, [:org_id, :task_id], where: "task_id IS NOT NULL")

    alter table(:agents) do
      add :seq_offset, :integer, null: false, default: 0
      add :previous_actor, :string
      add :next_actor, :string
      add :pending_move, :map
    end
  end
end
