defmodule Bree.Repo.Migrations.MCPServerDescription do
  use Ecto.Migration

  def change do
    alter table(:mcp_servers) do
      add :description, :text
    end
  end
end
