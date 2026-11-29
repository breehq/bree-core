defmodule Bree.Slack.Thread do
  @moduledoc "A Slack thread that is a conversation (ADR 0024). `thread_ts` is its first message's ts."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "slack_threads" do
    field :org_id, :binary_id
    field :connection_id, :binary_id
    field :conversation_id, :binary_id
    field :channel, :string
    field :channel_type, :string
    field :thread_ts, :string
    timestamps()
  end
end
