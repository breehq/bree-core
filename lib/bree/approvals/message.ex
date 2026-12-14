defmodule Bree.Approvals.Message do
  @moduledoc """
  A Slack message that asked someone to decide an approval: where it is, so
  it can show the outcome once there is one (`closed_at`), and its text.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "approval_messages" do
    field :org_id, :binary_id
    field :approval_id, :binary_id
    field :principal_id, :binary_id
    field :team_id, :string
    field :channel, :string
    field :ts, :string
    field :text, :string
    field :closed_at, :utc_datetime_usec
    timestamps()
  end
end
