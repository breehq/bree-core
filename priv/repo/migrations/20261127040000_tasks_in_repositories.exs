defmodule Bree.Repo.Migrations.TasksInRepositories do
  use Ecto.Migration

  # ADR 0017: which branches Bree may push to, per repository, and the
  # repository and commit a task's workspace starts from.

  def change do
    alter table(:git_repositories) do
      add :push_branches, {:array, :string}, null: false, default: ["bree/*"]
    end

    alter table(:tasks) do
      add :repository_id,
          references(:git_repositories,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :nilify_all
          )

      add :ref, :string
      add :commit, :string
    end
  end
end
