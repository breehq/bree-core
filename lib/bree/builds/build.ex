defmodule Bree.Builds.Build do
  @moduledoc """
  One build of an environment a repository defines, at one commit (ADRs 0016,
  0019). `building` while
  the builder runs its steps, `warming` while the warm stage runs on Substrate,
  then `ready` with the template and warm tag that workspaces start from, or
  `failed` with the error. `key` names what the warm stage depends on (the
  image and the runtime), so a build with the same key reuses a ready one's
  template and tag.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "environment_builds" do
    field :org_id, :binary_id
    field :repository_id, :binary_id
    field :environment, :string
    field :principal_id, :binary_id
    field :tree, :string
    field :ref, :string
    field :commit, :string
    field :status, :string
    field :steps, :map, default: %{}
    field :image, :string
    field :runtime, :map
    field :key, :string
    field :template, :string
    field :warm_tag, :string
    field :error, :string
    field :finished_at, :utc_datetime_usec
    timestamps()
  end

  def terminal?(%__MODULE__{status: s}), do: s in ["ready", "failed"]
end
