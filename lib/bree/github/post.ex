defmodule Bree.GitHub.Post do
  @moduledoc """
  A comment Bree posts on an issue or a pull request (ADR 0036).

  `kind: "mention"` (subject: the mention) is the one comment a person's
  mention gets: the front agent's latest reply to it, from `run_id`, or why
  a message never reached the agent, from `message_id`, whichever came last
  (`reply_at`), above a status block for each task it started or continued
  (`Bree.GitHub.TaskBlock`). It's created once and then edited, at most once
  every few seconds; `owed_at` is set while an edit is owed. `replied_at` is
  when its reply was last created or replaced, and `edited_at` when GitHub
  last took a change.

  Posted once and never edited: a short comment that pings the person when a
  task's outcome replaces a reply they saw long ago (`ping`, subject: the
  front agent's run, `parent_id`: the mention's post), why a message never
  reached the agent when no mention owns it (`failure`, subject: the
  message), a reply to a run no mention owns (`reply`, subject: the run),
  that a mention couldn't be taken in (`mention_failed`, subject: the
  mention), and what a collaborator Bree can't act for should do (`notice`,
  subject: the mention).

  A post is claimed before GitHub is called. `status`: `pending` while it's
  owed and nothing was sent, `posting` while a call may be under way, then
  `posted` (`comment_id` and `url` are GitHub's; `comment_kind` is
  `issue_comment` or `review_comment`), `folded` (a failure shown in its
  mention's comment), `empty` (nothing to say yet), `failed`, or `abandoned`:
  a claim whose job stopped before it kept GitHub's answer, which is never
  posted again. `digest` is the text as last posted.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "github_posts" do
    field :org_id, :binary_id
    field :repository_id, :binary_id
    field :number, :integer
    field :kind, :string
    field :subject_id, :binary_id
    field :parent_id, :binary_id
    field :run_id, :binary_id
    field :message_id, :binary_id
    field :reply_at, :utc_datetime_usec
    field :comment_id, :string
    field :comment_kind, :string
    field :url, :string
    field :digest, :string
    field :status, :string
    field :edited_at, :utc_datetime_usec
    field :replied_at, :utc_datetime_usec
    field :owed_at, :utc_datetime_usec
    timestamps()
  end
end
