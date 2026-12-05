defmodule Bree.Repo.Migrations.InstanceDraining do
  use Ecto.Migration

  def change do
    alter table(:core_instances) do
      add :draining, :boolean, null: false, default: false
    end
  end
end
