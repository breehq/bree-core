defmodule Bree.Extensions.HostedWorker do
  @moduledoc """
  The sandbox a version Bree built runs in: one sandbox forked from
  its build, serving that extension alone. It is suspended as soon as
  nothing sent to it is in flight (`in_flight`); a request through
  Substrate's router resumes it. `suspending_at` is set while a suspend is
  under way, and calls wait for it to finish.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "extension_workers" do
    field :org_id, :binary_id
    field :version_id, :binary_id
    field :sandbox_name, :string
    field :status, :string
    field :error, :string
    field :last_active_at, :utc_datetime_usec
    field :suspended_at, :utc_datetime_usec
    field :suspending_at, :utc_datetime_usec
    field :in_flight, :integer, default: 0
    field :retired_at, :utc_datetime_usec
    timestamps()
  end

  def statuses, do: ~w(starting ready failed retired deleted)
end
