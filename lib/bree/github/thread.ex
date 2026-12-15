defmodule Bree.GitHub.Thread do
  @moduledoc """
  An issue or a pull request that is a conversation (ADR 0036), once per
  repository and number. `kind` is `issue` or `pull_request`; `seen_at` is
  when the latest comment Bree took in was made, from which the next mention
  catches up. GitHub's times have whole seconds, so `seen_sources` lists what
  Bree took in at `seen_at` itself (`kind:id`).
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "github_threads" do
    field :org_id, :binary_id
    field :connection_id, :binary_id
    field :repository_id, :binary_id
    field :conversation_id, :binary_id
    field :number, :integer
    field :kind, :string
    field :seen_at, :utc_datetime_usec
    field :seen_sources, {:array, :string}, default: []
    timestamps()
  end
end
