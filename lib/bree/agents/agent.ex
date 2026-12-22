defmodule Bree.Agents.Agent do
  @moduledoc """
  One agent session: a harness in one sandbox. A conversation has one
  `front` agent; each task has one `task` agent, which has no conversation.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "agents" do
    field :org_id, :binary_id
    field :conversation_id, :binary_id
    field :app_id, :binary_id
    field :profile_version_id, :binary_id
    field :kind, :string
    field :harness, :string
    field :model, :string
    field :sandbox_name, :string
    field :status, :string
    field :last_error, :string
    field :last_error_code, :string
    field :event_cursor, :integer, default: 0
    field :acp_session_id, :string
    # The runner's log restarts in a new sandbox; its events are stored after the old one's.
    field :seq_offset, :integer, default: 0
    field :previous_sandbox, :string
    field :next_sandbox, :string
    field :pending_move, :map
    field :next_profile_version_id, :binary_id
    field :trial_tools, {:array, :string}
    field :owes_background, :boolean, default: false
    # When Substrate said it's taking the sandbox's worker away; nil once it's suspended.
    field :evicted_at, :utc_datetime_usec
    timestamps()
  end

  def kinds, do: ~w(front task run)
  # `deleted`: its sandbox is gone for good, and it takes no more messages.
  def statuses, do: ~w(pending ready failed deleted)
end
