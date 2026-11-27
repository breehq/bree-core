defmodule Bree.Tasks.Task do
  @moduledoc "A piece of work delegated by a front agent, done by one task agent in its workspace."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "tasks" do
    field :org_id, :binary_id
    field :conversation_id, :binary_id
    field :agent_id, :binary_id
    field :requested_by_id, :binary_id
    field :environment_id, :binary_id
    field :repository_id, :binary_id
    field :ref, :string
    field :commit, :string
    field :title, :string
    field :intent, :string
    field :status, :string
    field :result, :string
    timestamps()
  end

  def changeset(task, attrs) do
    task
    |> cast(attrs, [:title, :intent])
    |> validate_required([:title, :intent])
    |> validate_length(:title, max: 200)
    |> validate_length(:intent, max: 20_000)
  end

  def statuses, do: ~w(working idle failed cancelled)
end
