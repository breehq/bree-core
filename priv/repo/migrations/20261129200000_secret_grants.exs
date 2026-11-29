defmodule Bree.Repo.Migrations.SecretGrants do
  use Ecto.Migration

  def change do
    alter table(:secrets) do
      add :version, :integer, null: false, default: 1
      add :grant, :map
    end
  end
end
