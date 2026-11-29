defmodule Bree.Slack.Message do
  @moduledoc """
  A Slack message Bree received, once per (workspace, channel, ts) however many
  events carry it. `status`: `received` until it's handled, then `routed` to a
  conversation, `ignored`, `external` (from another workspace), `unlinked` (its
  sender has no Bree identity), `not_member`, `failed` or `deleted`. `event`
  holds Slack's event only until it's handled; after that the text lives only
  in the conversation message it became.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "slack_messages" do
    field :org_id, :binary_id
    field :connection_id, :binary_id
    field :channel, :string
    field :ts, :string
    field :thread_ts, :string
    field :slack_user, :string
    field :status, :string
    field :event, :map, redact: true
    field :attempts, :integer, default: 0
    field :principal_id, :binary_id
    field :message_id, :binary_id
    timestamps()
  end
end
