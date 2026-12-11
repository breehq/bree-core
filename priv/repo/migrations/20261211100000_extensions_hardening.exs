defmodule Bree.Repo.Migrations.ExtensionsHardening do
  use Ecto.Migration

  # ADR 0030: a tool call's lease carries how far its chain is from a person;
  # the lookups every action call and every prune make get indexes.

  def change do
    alter table(:extension_actors) do
      add :lease_hops, :integer, null: false, default: 0
    end

    create index(:extension_actors, [:lease_token_hash], where: "lease_token_hash IS NOT NULL")
    create index(:extension_deliveries, [:event_id], where: "status = 'pending'")
    create index(:extension_origins, [:extension_id, :kind])
    create index(:extension_agent_runs, [:extension_id, :status])
  end
end
