defmodule Bree.MCP.Authorization do
  @moduledoc """
  A person's authorization at an MCP server (ADR 0018): the tokens its
  authorization server (`issuer`) gave Bree to act as them there, sealed with
  the organization's key. Only the core uses them, for that person's own
  work.
  """
  use Bree.Schema

  schema "mcp_authorizations" do
    field :org_id, :binary_id
    field :server_id, :binary_id
    field :principal_id, :binary_id
    field :issuer, :string
    field :access, :binary, redact: true
    field :access_expires_at, :utc_datetime_usec
    field :refresh, :binary, redact: true
    timestamps()
  end
end
