defmodule Bree.Repo.Migrations.AppAgents do
  use Ecto.Migration

  def change do
    alter table(:agents) do
      add :app_id, references(:apps, type: :uuid)
    end
  end
end
