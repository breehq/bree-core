defmodule Bree.Network.Settings do
  @moduledoc """
  An organization's network settings (ADR 0033), its defaults when unset:

    * `ceiling`: the host patterns environment definitions may request; empty,
      so a repository widens nothing until an owner allows it;
    * `member_ceiling`: the host patterns the person an agent acts for may
      approve for their task; beyond it, only owners decide;
    * `requests_enabled`, `request_kinds`, `request_repositories`: whether
      agents may ask a person for access, which kinds, and where (all
      repositories when empty). Off by default.
  """
  use Bree.Schema

  @primary_key {:org_id, :binary_id, autogenerate: false}

  schema "network_settings" do
    field :ceiling, {:array, :string}, default: []
    field :member_ceiling, {:array, :string}, default: []
    field :requests_enabled, :boolean, default: false
    field :request_kinds, {:array, :string}, default: ["task"]
    field :request_repositories, {:array, :string}, default: []
    timestamps()
  end
end
