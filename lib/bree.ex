defmodule Bree do
  @moduledoc """
  Bree keeps the contexts that define your domain
  and business logic.

  Contexts are also responsible for managing your data, regardless
  if it comes from the database, an external API or others.
  """

  @doc """
  How often whoever waits for a broadcast reads the database anyway, in
  milliseconds. A broadcast is a hint and can be lost; the database is where
  what happened is kept.
  """
  def recheck_ms, do: Application.get_env(:bree, :recheck_ms, 2_000)
end
