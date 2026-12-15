defmodule Bree.Repo.Migrations.GithubThreadSeenSources do
  use Ecto.Migration

  def change do
    alter table(:github_threads) do
      add :seen_sources, {:array, :string}, null: false, default: []
    end
  end
end
