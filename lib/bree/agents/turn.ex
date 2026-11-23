defmodule Bree.Agents.Turn do
  @moduledoc "One unit of work for an agent, run as `principal_id`."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "turns" do
    field :org_id, :binary_id
    field :agent_id, :binary_id
    field :message_id, :binary_id
    field :principal_id, :binary_id
    field :status, :string
    field :stop_reason, :string
    field :error, :string
    field :started_at, :utc_datetime_usec
    field :completed_at, :utc_datetime_usec
    timestamps()
  end

  def statuses, do: ~w(queued running completed failed cancelled)
end
