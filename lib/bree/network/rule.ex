defmodule Bree.Network.Rule do
  @moduledoc """
  A baseline rule (ADR 0033): hosts every agent of the listed kinds may reach,
  in every repository or the listed ones. It names a preset Bree maintains, or
  its own hosts, ports and mode. Only owners write them.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "network_rules" do
    field :org_id, :binary_id
    field :preset, :string
    field :hosts, {:array, :string}, default: []
    field :ports, {:array, :integer}, default: []
    field :mode, :string
    field :kinds, {:array, :string}
    field :repositories, {:array, :string}, default: []
    field :created_by_id, :binary_id
    timestamps()
  end

  @doc "The hosts, ports and mode it allows, its preset's when it names one."
  def allow(%__MODULE__{preset: nil} = r), do: %{hosts: r.hosts, ports: r.ports, mode: r.mode}

  def allow(%__MODULE__{preset: name}) do
    p = Bree.Network.Presets.get(name)
    %{hosts: p.hosts, ports: p.ports, mode: p.mode}
  end

  @doc "Whether it applies to an agent of `kind` working in `repo_path` (nil for none)."
  def applies?(%__MODULE__{kinds: kinds, repositories: repos}, kind, repo_path),
    do: kind in kinds and (repos == [] or repo_path in repos)
end
