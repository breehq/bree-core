defmodule Bree.Extensions.AgentRuns do
  @moduledoc """
  `agents.run`: short-lived agents for judgments (ADR 0030). Each runs on
  Substrate like every agent, answers once through its `respond` tool, and
  its answer comes back to the actor as an `agent_run.answered` event.
  """

  def start(_ctx, _args, _seq), do: {:error, "failed", "agents.run isn't available yet"}
end
