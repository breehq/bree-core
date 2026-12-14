defmodule Bree.Repo.Migrations.ExtensionWorkerInFlight do
  use Ecto.Migration

  # A worker is suspended as soon as nothing sent to it is in flight; a call
  # waits out a suspend that has begun.
  def change do
    alter table(:extension_workers) do
      add :in_flight, :integer, null: false, default: 0
      add :suspending_at, :utc_datetime_usec
    end
  end
end
