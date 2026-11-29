defmodule Bree.Repo.Migrations.SlackMentionsOnly do
  use Ecto.Migration

  def change do
    alter table(:messages) do
      remove :addressed, :boolean, null: false, default: true
    end

    alter table(:slack_threads) do
      add :seen_ts, :string
    end
  end
end
