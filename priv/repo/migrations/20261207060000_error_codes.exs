defmodule Bree.Repo.Migrations.ErrorCodes do
  use Ecto.Migration

  def change do
    alter table(:agents) do
      add :last_error_code, :string
    end

    alter table(:messages) do
      add :error_code, :string
    end
  end
end
