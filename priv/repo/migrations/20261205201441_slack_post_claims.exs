defmodule Bree.Repo.Migrations.SlackPostClaims do
  use Ecto.Migration

  def change do
    alter table(:slack_posts) do
      add :sent, :integer
    end

    create index(:slack_posts, [:status],
             where: "status IN ('pending', 'posting', 'streaming')",
             name: :slack_posts_unfinished
           )
  end
end
