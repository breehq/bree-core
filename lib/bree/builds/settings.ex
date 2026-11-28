defmodule Bree.Builds.Settings do
  @moduledoc """
  How an organization's builds run (ADR 0023). `executor_idle_minutes` keeps
  its executors that long after their last step, so builds start warm; nil
  is the install's default, which scales to zero soon after.
  """
  use Bree.Schema

  @primary_key {:org_id, :binary_id, autogenerate: false}

  schema "build_settings" do
    field :executor_idle_minutes, :integer
    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(settings, attrs) do
    settings
    |> Ecto.Changeset.cast(attrs, [:executor_idle_minutes])
    |> Ecto.Changeset.validate_number(:executor_idle_minutes,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 7 * 24 * 60
    )
  end
end
