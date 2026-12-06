defmodule Bree.Slack.Post do
  @moduledoc """
  Something Bree posts to a thread, once: a front agent run's reply
  (`kind: "reply"`, subject: the run), why a message never reached
  the agent (`kind: "failure"`, subject: the message), that a message is still
  waiting for its answer (`kind: "waiting"`, subject: the message), or a task's
  status message (`kind: "task"`, subject: the task, edited as it changes).

  A post is claimed before Slack is called. `status`: `pending` while it's
  owed and nothing was sent, `posting` while a call may be under way,
  `streaming` once a reply's stream is open (`ts` is its message, `sent` the
  bytes of the reply streamed so far), then `posted`, `empty` (a run that
  wrote nothing), `failed`, or `abandoned`: a claim whose server stopped before
  it kept Slack's answer, which is never posted again.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "slack_posts" do
    field :org_id, :binary_id
    field :thread_id, :binary_id
    field :kind, :string
    field :subject_id, :binary_id
    field :ts, :string
    field :sent, :integer
    field :status, :string
    timestamps()
  end
end
