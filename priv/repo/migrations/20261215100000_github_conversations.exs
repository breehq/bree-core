defmodule Bree.Repo.Migrations.GitHubConversations do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADR 0036: issues and pull requests as conversations, and connections and
  # repositories that lose the app's access.

  def up do
    alter table(:git_connections) do
      add :status, :string, null: false, default: "active"
    end

    alter table(:git_repositories) do
      add :status, :string, null: false, default: "active"
    end

    create table(:github_threads, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :connection_id,
          references(:git_connections, type: :uuid, with: [org_id: :org_id]),
          null: false

      add :repository_id,
          references(:git_repositories,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :conversation_id,
          references(:conversations,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :number, :integer, null: false
      add :kind, :string, null: false
      add :seen_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:github_threads, [:org_id, :id])
    create unique_index(:github_threads, [:repository_id, :number])
    create unique_index(:github_threads, [:conversation_id])

    create table(:github_mentions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :connection_id,
          references(:git_connections, type: :uuid, with: [org_id: :org_id]),
          null: false

      add :repository_id,
          references(:git_repositories,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :number, :integer, null: false
      add :kind, :string, null: false
      add :source_kind, :string, null: false
      add :source_id, :string, null: false
      add :source_created_at, :utc_datetime_usec, null: false
      add :review_thread_id, :string
      add :author_id, :string, null: false
      add :author_login, :string, null: false
      add :delivery, :string, null: false
      add :status, :string, null: false
      add :payload, :map
      add :attempts, :integer, null: false, default: 0
      add :principal_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      add :message_id, references(:messages, type: :uuid, with: [org_id: :org_id])
      add :reaction_id, :string
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:github_mentions, [:connection_id, :source_kind, :source_id])
    create index(:github_mentions, [:repository_id, :number, :status])
    create index(:github_mentions, [:message_id])
    create index(:github_mentions, [:status], where: "status = 'received'")

    create table(:github_posts, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :repository_id,
          references(:git_repositories,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :number, :integer, null: false
      add :kind, :string, null: false
      add :subject_id, :uuid, null: false
      add :comment_id, :string
      add :digest, :string
      add :status, :string, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:github_posts, [:kind, :subject_id])

    create index(:github_posts, [:status],
             where: "status IN ('pending', 'posting')",
             name: :github_posts_unfinished
           )

    for table <- ~w(github_threads github_mentions github_posts), do: org_isolated(table)
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
