defmodule Bree.Conversations.Message do
  @moduledoc """
  Input for one agent. `source` says who sent it: a person (`human`), the front
  agent steering a task (`front_agent`), or the core relaying a task's outcome (`core`).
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
    field :reply_to_id, :binary_id
    timestamps(updated_at: false)
  end

  def changeset(message, attrs) do
    message
    |> cast(attrs, [:body])
    |> validate_required([:body, :source])
    |> validate_inclusion(:source, @sources)
    |> validate_length(:body, max: 100_000)
  end
end
