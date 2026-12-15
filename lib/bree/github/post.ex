defmodule Bree.GitHub.Post do
  @moduledoc """
  A comment Bree posts on an issue or a pull request, once (ADR 0036): a
  front agent run's reply (`kind: "reply"`, subject: the run), why a message
  never reached the agent (`failure`, subject: the message), that a mention
  couldn't be taken in (`mention_failed`, subject: the mention), what a
  collaborator Bree can't act for should do (`notice`, subject: the mention),
  or a task's status (`task`, subject: the task, edited as it changes).

  A post is claimed before GitHub is called. `status`: `pending` while it's
  owed and nothing was sent, `posting` while a call may be under way, then
  `posted` (`comment_id` is GitHub's), `empty` (a run that wrote nothing),
  `failed`, or `abandoned`: a claim whose job stopped before it kept GitHub's
  answer, which is never posted again. `digest` is the status comment's
  text as last posted.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "github_posts" do
    field :org_id, :binary_id
    field :repository_id, :binary_id
    field :number, :integer
    field :kind, :string
    field :subject_id, :binary_id
    field :comment_id, :string
    field :digest, :string
    field :status, :string
    timestamps()
  end
end
