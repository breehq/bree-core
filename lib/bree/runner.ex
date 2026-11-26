defmodule Bree.Runner do
  @moduledoc """
  The core's side of the core–runner protocol (`bree-runner/docs/protocol.md`).

  A target is `{atespace, actor_name}`. Every call goes through Substrate's router,
  which resumes a suspended actor, and carries a short-lived token for that actor.
  """

  @type target :: {String.t(), String.t()}
  @type error :: {:error, %{status: integer() | nil, error: String.t(), message: String.t()}}

  @callback info(target) :: {:ok, map()} | error
  @callback put_session(target, map()) :: {:ok, map()} | error
  @callback start_turn(target, map()) :: {:ok, map()} | error
  @callback cancel_turn(target, String.t()) :: {:ok, map()} | error
  @doc "Starts services beside the harness and waits until each is ready."
  @callback start_services(target, map()) :: {:ok, map()} | error
  @doc "Runs a command in the workspace: `%{command, env, timeout_s}`."
  @callback exec(target, map()) :: {:ok, map()} | error
  @callback answer_permission(target, String.t(), String.t()) :: {:ok, map()} | error
  @doc "Streams events after `after_seq` for up to `wait` seconds, calling `fun` for each one."
  @callback stream_events(target, non_neg_integer(), non_neg_integer(), (map() -> any())) ::
              :ok | error

  defp impl, do: Application.fetch_env!(:bree, __MODULE__)[:impl]

  def info(t), do: impl().info(t)
  def put_session(t, body), do: impl().put_session(t, body)
  def start_turn(t, body), do: impl().start_turn(t, body)
  def cancel_turn(t, turn_id), do: impl().cancel_turn(t, turn_id)
  def start_services(t, services), do: impl().start_services(t, services)
  def exec(t, body), do: impl().exec(t, body)
  def answer_permission(t, id, option), do: impl().answer_permission(t, id, option)
  def stream_events(t, after_seq, wait, fun), do: impl().stream_events(t, after_seq, wait, fun)
end
