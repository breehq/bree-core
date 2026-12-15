defmodule Bree.Repo.Migrations.GitHubMentionComments do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADR 0036: one comment per mention, holding its reply and its tasks' status.

  def up do
    alter table(:github_posts) do
      add :run_id, :uuid
      add :message_id, :uuid
      add :reply_at, :utc_datetime_usec
      add :parent_id, :uuid
      add :url, :string
      add :comment_kind, :string
      add :edited_at, :utc_datetime_usec
      add :replied_at, :utc_datetime_usec
      add :owed_at, :utc_datetime_usec
    end

    create unique_index(:github_posts, [:org_id, :id])

    create index(:github_posts, [:owed_at],
             where: "owed_at IS NOT NULL",
             name: :github_posts_owed
           )

    create table(:github_task_blocks, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :task_id,
          references(:tasks, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :post_id,
          references(:github_posts,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :moved_to_id, :uuid
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:github_task_blocks, [:task_id, :post_id])

    create unique_index(:github_task_blocks, [:task_id],
             where: "moved_to_id IS NULL",
             name: :github_task_blocks_current
           )

    create index(:github_task_blocks, [:post_id])

    org_isolated("github_task_blocks")
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
