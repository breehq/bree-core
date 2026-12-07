defmodule Bree.Repo.Migrations.GitAppsOwnerType do
  use Ecto.Migration

  def change do
    alter table(:git_apps) do
      add :owner_type, :string
    end
  end
end
