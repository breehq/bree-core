defmodule Bree.Environments.Environment do
  @moduledoc """
  An organization's definition of a workspace (ADR 0014). Each task runs in one;
  its workspace starts from the environment's template. `provisioning` until a
  first template is built, then `ready`; `failed` with the error.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "environments" do
    field :org_id, :binary_id
    field :name, :string
    field :status, :string
    field :template, :string
    field :spec_digest, :string
    field :error, :string
    field :build_id, :binary_id
    timestamps()
  end

  def changeset(env, attrs) do
    env
    |> cast(attrs, [:name])
    |> validate_required([:name])
    |> validate_format(:name, ~r/^[a-z0-9][a-z0-9-]{0,39}$/,
      message: "use lowercase letters, digits and dashes (up to 40)"
    )
    |> unique_constraint([:org_id, :name])
  end
end
