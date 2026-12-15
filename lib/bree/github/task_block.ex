defmodule Bree.GitHub.TaskBlock do
  @moduledoc """
  A task's status block in a mention's comment (ADR 0036). A task's block
  lives in the comment of the mention that last started or continued it;
  when a later mention continues it, the earlier block is kept as a line
  pointing to the later comment (`moved_to_id`: that comment's post).
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "github_task_blocks" do
    field :org_id, :binary_id
    field :task_id, :binary_id
    field :post_id, :binary_id
    field :moved_to_id, :binary_id
    timestamps()
  end
end
