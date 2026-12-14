defmodule Bree.Jobs.ExtensionApprovalClosed do
  @moduledoc """
  Edits every Slack message that asked an owner to approve a version, once
  it's settled, to say how (ADR 0030). Tried again while any can't be edited.
  """
  use Oban.Worker, queue: :extensions, max_attempts: 5

  alias Bree.Jobs
  alias Bree.Extensions.Approvals

  @impl true
  def perform(%Oban.Job{args: args} = job) do
    Jobs.in_org(job, fn ->
      case Approvals.close_messages(
             args["version_id"],
             args["outcome"],
             args["principal_id"],
             args["at"]
           ) do
        [] -> :ok
        open -> {:error, "#{length(open)} approval message(s) couldn't be edited"}
      end
    end)
  end
end
