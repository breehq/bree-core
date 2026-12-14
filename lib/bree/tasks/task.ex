defmodule Bree.Tasks.Task do
  @moduledoc """
  A piece of work delegated by a front agent, done by one task agent in a
  workspace of one repository (ADR 0019). `ref` and `commit` are where its
  workspace started; `branch` is the branch it works on (nil while that's the
  default branch), and `pull_request` the one it's for, if any.

  `expired` and `cancelled` are final. An expired task's sandbox is deleted,
  so it can't continue (ADR 0032).
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "tasks" do
    field :org_id, :binary_id
    field :conversation_id, :binary_id
    field :agent_id, :binary_id
    field :requested_by_id, :binary_id
    field :repository_id, :binary_id
    field :environment, :string
    field :build_id, :binary_id
    field :ref, :string
    field :commit, :string
    field :branch, :string
    field :pull_request, :integer
    field :pull_request_url, :string
    field :title, :string
    field :intent, :string
    field :status, :string
    field :result, :string
    field :last_active_at, :utc_datetime_usec
    field :pull_request_closed_at, :utc_datetime_usec
    field :expired_at, :utc_datetime_usec
    field :expired_reason, :string
    timestamps()
  end

  def changeset(task, attrs) do
    task
    |> cast(attrs, [:title, :intent])
    |> validate_required([:title, :intent])
    |> validate_length(:title, max: 200)
    |> validate_length(:intent, max: 20_000)
  end

  def statuses, do: ~w(working idle failed cancelled expired)

  @doc "Statuses after which a task takes no more work."
  def ended, do: ~w(cancelled expired)

  def expired_reasons, do: ~w(pull_request_closed inactive)
end
