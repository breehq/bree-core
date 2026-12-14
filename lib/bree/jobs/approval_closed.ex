defmodule Bree.Jobs.ApprovalClosed do
  @moduledoc """
  Edits every Slack message that asked someone to decide an approval, once
  it's closed, to show the outcome (ADR 0035). Tried again while any can't
  be edited.
  """
  use Oban.Worker, queue: :events, max_attempts: 5, unique: [keys: [:approval_id]]

  alias Bree.Jobs

  @impl true
  def perform(%Oban.Job{args: args} = job) do
    Jobs.in_org(job, fn ->
      case Bree.Approvals.Slack.close_messages(args["approval_id"], args["at"]) do
        [] -> :ok
        open -> {:error, "#{length(open)} approval message(s) couldn't be edited"}
      end
    end)
  end
end
