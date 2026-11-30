defmodule Bree.Repo.Migrations.BuildContents do
  use Ecto.Migration

  def change do
    alter table(:environment_builds) do
      add :contents, :string
      add :behind, :boolean, null: false, default: false
    end
  end
end
