defmodule Bree.MCP.Server do
  @moduledoc """
  An MCP server an owner registered for the organization (ADR 0018). Its
  `name` namespaces its tools (`<name>__<tool>`); `url` is its streamable
  HTTP endpoint. `auth` is how the core authenticates to it:

    * `none`;
    * `secret`: the organization secret `secret_name`, sent in `header`
      after `prefix`;
    * `person`: each person's own OAuth authorization, acting as the person
      the agent acts for. `oauth` holds what discovery found (issuer,
      endpoints, resource, the redirect URI registered) and `client_id` and
      `client_secret` (sealed) Bree's client there.

  `description` is the owner's one line on what the server is for, which
  agents read in the tool gateway's instructions and the catalog.

  `kinds` are the kinds of agent offered its tools; `tools_mode` and
  `tools_allowed` are its switch in the tool policy. `tools` is its last
  shared tool list as the server described it, fresh until
  `tools_expire_at`; `protocol_version` the version it spoke.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "mcp_servers" do
    field :org_id, :binary_id
    field :name, :string
    field :description, :string
    field :url, :string
    field :auth, :string
    field :secret_name, :string
    field :header, :string
    field :prefix, :string
    field :kinds, {:array, :string}
    field :tools_mode, :string, default: "inherit"
    field :tools_allowed, {:array, :string}, default: []
    field :protocol_version, :string
    field :tools, {:array, :map}, default: []
    field :tools_fetched_at, :utc_datetime_usec
    field :tools_expire_at, :utc_datetime_usec
    field :last_error, :string
    field :oauth, :map
    field :client_id, :string
    field :client_secret, :binary, redact: true
    field :scopes, {:array, :string}, default: []
    field :created_by_id, :binary_id
    timestamps()
  end
end
