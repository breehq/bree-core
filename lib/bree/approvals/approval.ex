defmodule Bree.Approvals.Approval do
  @moduledoc """
  Something a person is asked to decide (ADR 0035): a tool call a rule says
  to ask about, an agent's request for network access, a version of an
  extension, or making a profile's version active. `kind` says which; `details` are what's asked, in the kind's
  own terms, and `context` is what the agent was doing when it asked.

  `status` is `pending` until someone decides or it expires; then
  `approved`, `declined`, `expired`, or `ended` (its task ended first);
  extension versions may also be `superseded` or `merged_live`. `decision`
  is the option it was approved with, such as `session` for a tool call or
  `baseline` for network access.

  `agent_id`, `task_id` and `conversation_id` say whose work it's for, so a
  session's pending approvals can be listed wherever that session is shown.
  `subject_id` is the extension or profile version an approval is about.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "approvals" do
    field :org_id, :binary_id
    field :kind, :string
    field :status, :string
    field :title, :string
    field :summary, :string, default: ""
    field :details, :map, default: %{}
    field :context, :map, default: %{}
    field :agent_id, :binary_id
    field :task_id, :binary_id
    field :conversation_id, :binary_id
    field :subject_id, :binary_id
    field :principal_id, :binary_id
    field :deciders, :string
    field :decision, :string
    field :decided_by_id, :binary_id
    field :decided_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    timestamps()
  end

  def kinds, do: ~w(tool_call network_access extension_version profile_activation)
end
