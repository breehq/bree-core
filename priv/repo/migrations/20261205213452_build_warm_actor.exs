defmodule Bree.Repo.Migrations.BuildWarmActor do
  use Ecto.Migration

  def change do
    alter table(:environment_builds) do
      add :warm_actor, :string
    end
  end
end
