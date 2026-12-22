defmodule Bree.Conversations.Message do
  @moduledoc """
  Input for one agent. `source` says who sent it: a person (`human`), the front
  agent steering a task (`front_agent`), or the core relaying a task's outcome
  (`core`), or a connected app working as itself (`app`). `conversation_id`
  is where it was said, and where a task's outcome
  goes; a message sent to a task directly has none.

  A message is sent to the agent as soon as it can be (ADR 0020): `queued`,
  then `sent`, then `inserted` once the agent took it in, into `run_id`.
  `failed` and `cancelled` messages never reached the agent.

  `key` names what a message from the core is about, such as a run that ended:
  an agent is sent one message per key.
  """
  use Bree.Schema

  @sources ~w(human front_agent core extension app)

  schema "messages" do
    field :org_id, :binary_id
    field :conversation_id, :binary_id
    field :agent_id, :binary_id
    field :principal_id, :binary_id
    field :source, :string
    field :body, :string
    field :context, :string
    field :key, :string
    field :status, :string, default: "queued"
    field :run_id, :binary_id
    field :acp_message_id, :string
    field :error, :string
    # Set when an owner can fix what failed: a `Bree.Agents.SetupError` code.
    field :error_code, :string
    field :sent_at, :utc_datetime_usec
    timestamps(updated_at: false)
  end

  def statuses, do: ~w(queued sent inserted failed cancelled)

  def changeset(message, attrs) do
    message
    |> cast(attrs, [:body, :context])
    |> validate_required([:body, :source])
    |> validate_inclusion(:source, @sources)
    |> validate_length(:body, max: 100_000)
    |> validate_length(:context, max: 100_000, count: :bytes)
  end
end
