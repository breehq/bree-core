defmodule Bree.Clock do
  @moduledoc """
  The time extensions' timers, deadlines and schedules run on. Tests move it
  forward on every node with `advance/1`; nothing else changes it.
  """

  @key {__MODULE__, :offset_ms}

  @spec now() :: DateTime.t()
  def now, do: DateTime.add(DateTime.utc_now(), :persistent_term.get(@key, 0), :millisecond)

  @doc "Moves this node's clock forward by `ms`."
  def advance(ms) when is_integer(ms) and ms >= 0,
    do: :persistent_term.put(@key, :persistent_term.get(@key, 0) + ms)

  @doc "Puts this node's clock back to real time."
  def reset, do: :persistent_term.erase(@key)
end
