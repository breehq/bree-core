defmodule Bree.Slack.Post do
  @moduledoc """
  Something Bree posts to a thread, once: a front agent run's reply
  (`kind: "reply"`, subject: the run), why a message never reached
  the agent (`kind: "failure"`, subject: the message), or a task's status message
  (`kind: "task"`, subject: the task, edited as it changes).
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "slack_posts" do
    field :org_id, :binary_id
    field :thread_id, :binary_id
    field :kind, :string
    field :subject_id, :binary_id
    field :ts, :string
    field :status, :string
    timestamps()
  end
end
