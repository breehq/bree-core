defmodule Bree.Extensions.HostedWorker do
  @moduledoc """
  The sandbox a version Bree built runs in: one Substrate actor forked from
  its build, serving that extension alone. Idle ones are suspended; a request
  through Substrate's router resumes them.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "extension_workers" do
    field :org_id, :binary_id
    field :version_id, :binary_id
    field :actor_name, :string
    field :status, :string
    field :error, :string
    field :last_active_at, :utc_datetime_usec
    field :suspended_at, :utc_datetime_usec
    field :retired_at, :utc_datetime_usec
    timestamps()
  end

  def statuses, do: ~w(starting ready failed retired deleted)
end
