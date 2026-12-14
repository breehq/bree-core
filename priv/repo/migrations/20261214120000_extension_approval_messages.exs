defmodule Bree.Repo.Migrations.ExtensionApprovalMessages do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADR 0030: each Slack message asking an owner to approve a version, so
  # every copy can show the decision once one is made; and why nobody could
  # be asked, when nobody could.

  def up do
    create table(:extension_approval_messages, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :version_id,
          references(:extension_versions,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :principal_id,
          references(:principals, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :team_id, :string, null: false
      add :channel, :string, null: false
      add :ts, :string, null: false
      add :text, :text, null: false
      add :closed_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:extension_approval_messages, [:org_id, :id])
    create index(:extension_approval_messages, [:version_id])
    org_isolated("extension_approval_messages")

    alter table(:extension_versions) do
      add :approval_error, :text
    end
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
