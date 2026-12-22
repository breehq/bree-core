defmodule Bree.Agents.Run do
  @moduledoc """
  An agent's foreground work, from leaving `idle` until it reports `idle`
  again (ADR 0020). Every message the agent takes in meanwhile joins it.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "runs" do
    field :org_id, :binary_id
    field :agent_id, :binary_id
    field :profile_version_id, :binary_id
    field :status, :string
    field :stop_reason, :string
    field :error, :string
    field :started_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    timestamps()
  end

  def statuses, do: ~w(running completed cancelled failed)
end
