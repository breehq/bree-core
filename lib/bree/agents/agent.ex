defmodule Bree.Agents.Agent do
  @moduledoc """
  One agent session: a harness in one Substrate actor. A conversation has one
  `front` agent; each task has one `task` agent, which has no conversation.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "agents" do
    field :org_id, :binary_id
    field :conversation_id, :binary_id
    field :kind, :string
    field :harness, :string
    field :model, :string
    field :actor_name, :string
    field :status, :string
    field :last_error, :string
    field :event_cursor, :integer, default: 0
    field :acp_session_id, :string
    timestamps()
  end

  def kinds, do: ~w(front task)
  def statuses, do: ~w(pending ready failed deleted)
end
