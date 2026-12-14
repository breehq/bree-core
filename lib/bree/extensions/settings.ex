defmodule Bree.Extensions.Settings do
  @moduledoc """
  An organization's extension settings (ADR 0034): `idle_expiry_days`, how
  long a workflow instance with nothing to wait for is kept before its final
  delivery. A workflow instance type that declares its own period in its
  manifest uses that instead. Nil is the default.
  """
  use Bree.Schema

  @primary_key {:org_id, :binary_id, autogenerate: false}

  @default_idle_expiry_days 30
  @max_days 365

  schema "extension_settings" do
    field :idle_expiry_days, :integer
    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(settings, attrs) do
    settings
    |> cast(attrs, [:idle_expiry_days])
    |> validate_number(:idle_expiry_days,
      greater_than_or_equal_to: 1,
      less_than_or_equal_to: @max_days
    )
  end

  def max_days, do: @max_days

  @doc "The settings in effect, defaults filled in."
  def effective(%__MODULE__{} = s),
    do: %{idle_expiry_days: s.idle_expiry_days || @default_idle_expiry_days}
end
