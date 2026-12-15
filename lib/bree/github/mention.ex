defmodule Bree.GitHub.Mention do
  @moduledoc """
  A mention of Bree on GitHub (ADR 0036), once per connection and the
  comment, review or issue it's in (`source_kind`: `issue_comment`,
  `review_comment`, `review`, `issue` or `pull_request`). `status`:
  `received` until it's handled, then `routed` to a conversation, `ignored`,
  `no_access` (its author can't write to the repository), `unlinked`,
  `not_member` or `failed`. `payload` holds what GitHub said only until it's
  handled; after that the text lives only in the conversation message it
  became. `review_thread_id` is the review thread a review comment is in.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "github_mentions" do
    field :org_id, :binary_id
    field :connection_id, :binary_id
    field :repository_id, :binary_id
    field :number, :integer
    field :kind, :string
    field :source_kind, :string
    field :source_id, :string
    field :source_created_at, :utc_datetime_usec
    field :review_thread_id, :string
    field :author_id, :string
    field :author_login, :string
    field :delivery, :string
    field :status, :string
    field :payload, :map, redact: true
    field :attempts, :integer, default: 0
    field :principal_id, :binary_id
    field :message_id, :binary_id
    field :reaction_id, :string
    timestamps()
  end
end
