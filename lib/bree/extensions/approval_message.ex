defmodule Bree.Extensions.ApprovalMessage do
  @moduledoc """
  A Slack message that asked an owner to approve a version (ADR 0030): where
  it is, so it can show the decision once one is made (`closed_at`), and the
  text it asked with.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "extension_approval_messages" do
    field :org_id, :binary_id
    field :version_id, :binary_id
    field :principal_id, :binary_id
    field :team_id, :string
    field :channel, :string
    field :ts, :string
    field :text, :string
    field :closed_at, :utc_datetime_usec
    timestamps()
  end
end
