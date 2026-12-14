defmodule Bree.Repo.Migrations.McpProxyAndApprovals do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADR 0018: MCP servers an organization registers, people's authorizations
  # at them, and the tool-call policy. ADR 0035: one approval mechanism; a
  # network request becomes an approval (same id) with its hosts as details,
  # and an extension version's Slack messages become the approval's.

  def up do
    create table(:approvals, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :kind, :string, null: false
      add :status, :string, null: false
      add :title, :text, null: false
      add :summary, :text, null: false, default: ""
      add :details, :map, null: false, default: %{}
      add :context, :map, null: false, default: %{}

      add :agent_id,
          references(:agents, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all)

      add :task_id,
          references(:tasks, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all)

      add :conversation_id,
          references(:conversations, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all)

      add :subject_id, :uuid

      add :principal_id,
          references(:principals, type: :uuid, with: [org_id: :org_id], on_delete: :nilify_all)

      add :deciders, :string, null: false
      add :decision, :string
      add :decided_by_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      add :decided_at, :utc_datetime_usec
      add :expires_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:approvals, [:org_id, :id])
    create index(:approvals, [:org_id, :status, :inserted_at])
    create index(:approvals, [:agent_id, :inserted_at])
    create index(:approvals, [:task_id], where: "task_id IS NOT NULL")
    create index(:approvals, [:conversation_id], where: "conversation_id IS NOT NULL")
    create index(:approvals, [:kind, :subject_id], where: "subject_id IS NOT NULL")
    create index(:approvals, [:status, :expires_at], where: "status = 'pending'")

    create table(:approval_messages, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :approval_id,
          references(:approvals, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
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

    create index(:approval_messages, [:approval_id])

    create table(:tool_policy_settings, primary_key: false) do
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :mode, :string, null: false, default: "all"
      add :allowed, {:array, :string}, null: false, default: []
      timestamps(type: :utc_datetime_usec)
    end

    create table(:tool_policy_rules, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :tool, :string, null: false
      add :outcome, :string, null: false
      add :kinds, {:array, :string}, null: false, default: []
      add :repositories, {:array, :string}, null: false, default: []
      add :environments, {:array, :string}, null: false, default: []
      add :roles, {:array, :string}, null: false, default: []
      add :surfaces, {:array, :string}, null: false, default: []
      add :extension, :boolean
      add :approvers, :string
      add :timeout_seconds, :integer
      add :created_by_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      timestamps(type: :utc_datetime_usec)
    end

    create index(:tool_policy_rules, [:org_id])

    create table(:mcp_servers, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :name, :string, null: false
      add :url, :text, null: false
      add :auth, :string, null: false
      add :secret_name, :string
      add :header, :string
      add :prefix, :string
      add :kinds, {:array, :string}, null: false
      add :tools_mode, :string, null: false, default: "inherit"
      add :tools_allowed, {:array, :string}, null: false, default: []
      add :protocol_version, :string
      add :tools, {:array, :map}, null: false, default: []
      add :tools_fetched_at, :utc_datetime_usec
      add :tools_expire_at, :utc_datetime_usec
      add :last_error, :text
      add :oauth, :map
      add :client_id, :text
      add :client_secret, :binary
      add :scopes, {:array, :string}, null: false, default: []
      add :created_by_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:mcp_servers, [:org_id, :name])
    create unique_index(:mcp_servers, [:org_id, :id])

    create table(:mcp_authorizations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :server_id,
          references(:mcp_servers, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :principal_id,
          references(:principals, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :issuer, :text, null: false
      add :access, :binary, null: false
      add :access_expires_at, :utc_datetime_usec
      add :refresh, :binary
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:mcp_authorizations, [:server_id, :principal_id])

    for t <-
          ~w(approvals approval_messages tool_policy_settings tool_policy_rules mcp_servers mcp_authorizations),
        do: org_isolated(t)

    flush()
    repo().query!("SELECT set_config('bree.system', 'on', true)")

    network_requests_to_approvals()
    extension_messages_to_approvals()
  end

  defp network_requests_to_approvals do
    repo().query!("""
    INSERT INTO approvals (id, org_id, kind, status, title, summary, details, context,
      agent_id, task_id, conversation_id, principal_id, deciders, decision,
      decided_by_id, decided_at, expires_at, inserted_at, updated_at)
    SELECT r.id, r.org_id, 'network_access', r.status,
      'Network access to ' || array_to_string(r.hosts, ', '),
      r.reason,
      jsonb_build_object('hosts', to_jsonb(r.hosts), 'ports', to_jsonb(r.ports), 'mode', r.mode),
      r.context, r.agent_id, r.task_id, a.conversation_id, r.principal_id,
      'person_or_owners', r.scope, r.decided_by_id, r.decided_at, r.expires_at,
      r.inserted_at, r.updated_at
    FROM network_requests r JOIN agents a ON a.id = r.agent_id
    """)

    drop index(:network_requests, [:org_id, :status])
    drop index(:network_requests, [:agent_id, :inserted_at])
    drop index(:network_requests, [:status, :expires_at])

    alter table(:network_requests) do
      remove :agent_id
      remove :task_id
      remove :principal_id
      remove :context
      remove :status
      remove :scope
      remove :decided_by_id
      remove :decided_at
      remove :expires_at
    end

    create unique_index(:network_requests, [:org_id, :id])

    execute("""
    ALTER TABLE network_requests ADD CONSTRAINT network_requests_approval_fkey
      FOREIGN KEY (org_id, id) REFERENCES approvals (org_id, id) ON DELETE CASCADE
    """)
  end

  defp extension_messages_to_approvals do
    %{rows: versions} =
      repo().query!("""
      SELECT v.id FROM extension_versions v
      WHERE v.status = 'pending'
        OR EXISTS (SELECT 1 FROM extension_approval_messages m WHERE m.version_id = v.id)
      """)

    for [version_id] <- versions do
      repo().query!(
        """
        INSERT INTO approvals (id, org_id, kind, status, title, summary, subject_id, deciders,
          decided_by_id, decided_at, inserted_at, updated_at)
        SELECT $1, v.org_id, 'extension_version',
          CASE
            WHEN v.status = 'pending' THEN 'pending'
            WHEN v.status = 'declined' THEN 'declined'
            WHEN v.approved_by_id IS NOT NULL THEN 'approved'
            WHEN v.status = 'active' THEN 'merged_live'
            ELSE 'superseded'
          END,
          e.name || ' (an extension) asks to run version ' || left(v.digest, 24),
          '', v.id, 'owners', v.approved_by_id, v.approved_at, v.inserted_at, v.updated_at
        FROM extension_versions v JOIN extensions e ON e.id = v.extension_id
        WHERE v.id = $2
        """,
        [Ecto.UUID.dump!(UUIDv7.generate()), version_id]
      )
    end

    repo().query!("""
    INSERT INTO approval_messages (id, org_id, approval_id, principal_id, team_id, channel, ts,
      text, closed_at, inserted_at, updated_at)
    SELECT m.id, m.org_id, a.id, m.principal_id, m.team_id, m.channel, m.ts, m.text,
      m.closed_at, m.inserted_at, m.updated_at
    FROM extension_approval_messages m
    JOIN approvals a ON a.kind = 'extension_version' AND a.subject_id = m.version_id
    """)

    drop table(:extension_approval_messages)
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
