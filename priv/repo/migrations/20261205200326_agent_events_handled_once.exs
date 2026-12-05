defmodule Bree.Repo.Migrations.AgentEventsHandledOnce do
  use Ecto.Migration

  def change do
    create unique_index(:runs, [:agent_id],
             where: "status = 'running'",
             name: :runs_one_running_per_agent
           )

    alter table(:messages) do
      add :key, :string
    end

    create unique_index(:messages, [:agent_id, :key], where: "key IS NOT NULL")
  end
end
