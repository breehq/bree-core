defmodule Bree.Repo.Migrations.GitAppsCreatedBySetup do
  use Ecto.Migration

  # A fresh install creates its GitHub App with the setup code, before anyone has signed in.
  def change do
    alter table(:git_apps) do
      modify :created_by_id, :uuid, null: true, from: {:uuid, null: false}
    end
  end
end
