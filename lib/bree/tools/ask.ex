defmodule Bree.Tools.Ask do
  @moduledoc """
  A tool call a rule said to ask about: the details of the approval of kind
  `tool_call` with the same id (ADR 0035). `call_key` identifies the call
  (the agent, the person it acts for, the tool and its arguments), so a
  retry of the same call attaches to this approval. `run_status` is nil
  until the approved call is claimed to run, then `running` and `done`;
  `result` is what it returned, kept for retries a few minutes.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: false}

  schema "tool_call_asks" do
    field :org_id, :binary_id
    field :call_key, :string
    field :run_status, :string
    field :result, :binary
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    timestamps()
  end
end
