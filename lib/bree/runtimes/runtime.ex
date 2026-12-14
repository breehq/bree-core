defmodule Bree.Runtimes.Runtime do
  @moduledoc """
  An organization's place on Substrate (ADR 0012): its atespace and the sandbox
  template its agents start from. `provisioning` until a first template is
  built, then `ready`; `failed` with the error. A new spec builds a new template
  while the current one keeps serving.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:org_id, :binary_id, autogenerate: false}
  schema "org_runtimes" do
    field :status, :string
    field :template, :string
    field :spec_digest, :string
    field :error, :string
    timestamps(type: :utc_datetime_usec)
  end
end
