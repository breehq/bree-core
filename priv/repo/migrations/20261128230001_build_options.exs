defmodule Bree.Repo.Migrations.BuildOptions do
  use Ecto.Migration

  def change do
    alter table(:environment_builds) do
      add :options, :map, null: false, default: %{}
    end
  end
end
