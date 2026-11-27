defmodule Bree.Tools.Policy do
  @moduledoc """
  Where an organization's restrictions on tool calls are decided (ADR 0018):
  for Bree's own tools and, later, for tools proxied from other MCP servers.
  Every call passes through `check/3` before it runs. No restrictions are
  configurable yet, so every offered tool is allowed.
  """

  alias Bree.Tools.Context

  @spec check(Context.t(), String.t(), map) :: :ok | {:error, String.t()}
  def check(%Context{}, _tool, _args), do: :ok
end
