defmodule Bree.Conversations.Message do
  @moduledoc """
  Input for one agent. `source` says who sent it: a person (`human`), the front
  agent steering a task (`front_agent`), or the core relaying a task's outcome
  (`core`). `conversation_id` is where it was said, and where a task's outcome
  goes; a message sent to a task directly has none.

  A message is sent to the agent as soon as it can be (ADR 0020): `queued`,
  then `sent`, then `inserted` once the agent took it in, into `run_id`.
  `failed` and `cancelled` messages never reached the agent. A message that
  wasn't `addressed` to the agent was said where it listens, such as a Slack
  thread it follows.
  """
  use Bree.Schema

  @sources ~w(human front_agent core)

  schema "messages" do
    field :org_id, :binary_id
    field :conversation_id, :binary_id
    field :agent_id, :binary_id
    field :principal_id, :binary_id
    field :source, :string
    field :body, :string
    field :status, :string, default: "queued"
    field :run_id, :binary_id
    field :acp_message_id, :string
    field :error, :string
    field :sent_at, :utc_datetime_usec
    field :addressed, :boolean, default: true
    timestamps(updated_at: false)
  end

  def statuses, do: ~w(queued sent inserted failed cancelled)

  def changeset(message, attrs) do
    message
    |> cast(attrs, [:body])
    |> validate_required([:body, :source])
    |> validate_inclusion(:source, @sources)
    |> validate_length(:body, max: 100_000)
  end
end
