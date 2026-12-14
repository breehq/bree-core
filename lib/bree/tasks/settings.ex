defmodule Bree.Tasks.Settings do
  @moduledoc """
  When an organization's tasks end by themselves (ADR 0032): a task whose
  pull request was merged or closed ends `pull_request_closed_hours` later,
  and one without activity ends after `inactive_hours`. Nil is the default.
  """
  use Bree.Schema

  @primary_key {:org_id, :binary_id, autogenerate: false}

  @default_pull_request_closed_hours 24
  @default_inactive_hours 14 * 24
  @max_hours 365 * 24

  schema "task_settings" do
    field :pull_request_closed_hours, :integer
    field :inactive_hours, :integer
    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(settings, attrs) do
    settings
    |> cast(attrs, [:pull_request_closed_hours, :inactive_hours])
    |> validate_number(:pull_request_closed_hours,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: @max_hours
    )
    |> validate_number(:inactive_hours,
      greater_than_or_equal_to: 1,
      less_than_or_equal_to: @max_hours
    )
  end

  def max_hours, do: @max_hours

  @doc "The periods in effect, defaults filled in."
  def effective(%__MODULE__{} = s) do
    %{
      pull_request_closed_hours:
        s.pull_request_closed_hours || @default_pull_request_closed_hours,
      inactive_hours: s.inactive_hours || @default_inactive_hours
    }
  end
end
