defmodule Bree.Tools.Policy.Settings do
  @moduledoc """
  An organization's switch over tool calls (ADR 0018): `all` (the default)
  lets every offered tool through, `none` none, and `listed` only the tools
  `allowed` names (exact names or `<server>__*`). Rules decide before the
  switch; it's what applies when no rule matches.
  """
  use Bree.Schema

  @primary_key {:org_id, :binary_id, autogenerate: false}

  schema "tool_policy_settings" do
    field :mode, :string, default: "all"
    field :allowed, {:array, :string}, default: []
    timestamps()
  end
end
