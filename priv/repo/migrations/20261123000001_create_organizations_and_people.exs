defmodule Bree.Repo.Migrations.CreateOrganizationsAndPeople do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADRs 0009 and 0011. Users and signing in are global to the install;
  # memberships (principals) and invitations belong to an organization.

  def up do
    execute """
    CREATE FUNCTION bree_org() RETURNS uuid LANGUAGE sql STABLE
      AS $$ SELECT nullif(current_setting('bree.org_id', true), '')::uuid $$
    """

    execute """
    CREATE FUNCTION bree_system() RETURNS boolean LANGUAGE sql STABLE
      AS $$ SELECT coalesce(current_setting('bree.system', true), '') = 'on' $$
    """

    create table(:organizations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :string, null: false
      add :slug, :string, null: false
      add :atespace, :string, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:organizations, [:slug])
    create unique_index(:organizations, [:atespace])

    create table(:users, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :string, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create table(:user_emails, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), null: false
      add :email, :string, null: false
      add :verified_at, :utc_datetime_usec, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:user_emails, [:email])
    create index(:user_emails, [:user_id])

    create table(:user_identities, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), null: false
      add :provider, :string, null: false
      add :subject, :string, null: false
      add :login, :string
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:user_identities, [:provider, :subject])
    create index(:user_identities, [:user_id])

    create table(:instance_admins, primary_key: false) do
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), primary_key: true
      add :granted_at, :utc_datetime_usec, null: false
    end

    create table(:setup_codes, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :code_hash, :binary, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :used_at, :utc_datetime_usec
      add :used_by_id, references(:users, type: :uuid)
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:setup_codes, [:code_hash])

    create table(:device_authorizations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :device_code_hash, :binary, null: false
      add :user_code, :string, null: false
      add :client_label, :string, null: false
      add :scopes, {:array, :string}, null: false
      add :setup_code_id, references(:setup_codes, type: :uuid)
      add :status, :string, null: false
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all)
      add :expires_at, :utc_datetime_usec, null: false
      add :decided_at, :utc_datetime_usec
      add :consumed_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:device_authorizations, [:device_code_hash])
    create unique_index(:device_authorizations, [:user_code], where: "status = 'pending'")

    create table(:user_sessions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), null: false
      add :client_label, :string, null: false
      add :scopes, {:array, :string}, null: false
      add :access_hash, :binary, null: false
      add :access_expires_at, :utc_datetime_usec, null: false
      add :refresh_hash, :binary, null: false
      add :previous_refresh_hash, :binary
      add :refresh_expires_at, :utc_datetime_usec, null: false
      add :last_used_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:user_sessions, [:access_hash])
    create unique_index(:user_sessions, [:refresh_hash])
    create unique_index(:user_sessions, [:previous_refresh_hash])
    create index(:user_sessions, [:user_id])

    create table(:principals, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :kind, :string, null: false
      add :handle, :string, null: false
      add :name, :string, null: false
      add :user_id, references(:users, type: :uuid)
      add :role, :string
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:principals, [:org_id, :id])
    create unique_index(:principals, [:org_id, :handle])
    create unique_index(:principals, [:org_id, :user_id], where: "user_id IS NOT NULL")

    create table(:invitations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :email, :string, null: false
      add :role, :string, null: false

      add :invited_by_id, references(:principals, type: :uuid, with: [org_id: :org_id]),
        null: false

      add :status, :string, null: false
      add :accepted_by_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      add :expires_at, :utc_datetime_usec, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:invitations, [:org_id, :email], where: "status = 'pending'")
    create index(:invitations, [:email], where: "status = 'pending'")

    org_isolated(:organizations, "id")
    org_isolated(:principals)
    org_isolated(:invitations)
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
