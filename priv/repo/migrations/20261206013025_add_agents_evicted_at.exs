defmodule Bree.Repo.Migrations.AddAgentsEvictedAt do
  use Ecto.Migration

  def change do
    alter table(:agents) do
      add :evicted_at, :utc_datetime_usec
    end
  end
end
