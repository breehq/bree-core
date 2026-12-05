defmodule Bree.Repo.Migrations.AddOban do
  use Ecto.Migration

  # Oban's tables are the install's, not an organization's: jobs name
  # organizations in their arguments, and carry ids only.
  def up, do: Oban.Migration.up()
  def down, do: Oban.Migration.down(version: 1)
end
