defmodule Bree.Repo.Migrations.TaskExpiry do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADR 0032: a task ends a while after its pull request closes, or after a
  # time without activity, and its sandbox is deleted.

  def up do
    alter table(:tasks) do
      add :last_active_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() at time zone 'utc')")

      add :pull_request_closed_at, :utc_datetime_usec
      add :expired_at, :utc_datetime_usec
      add :expired_reason, :string
    end

    create index(:tasks, [:status, :last_active_at])

    create table(:task_settings, primary_key: false) do
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :pull_request_closed_hours, :integer
      add :inactive_hours, :integer
      timestamps(type: :utc_datetime_usec)
    end

    org_isolated(:task_settings)
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
