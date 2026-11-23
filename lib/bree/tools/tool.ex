defmodule Bree.Tools.Tool do
  @moduledoc "A tool the core offers to agents over MCP."

  alias Bree.Agents.Agent
  alias Bree.Tools.Context

  @callback name() :: String.t()
  @callback description() :: String.t()
  @doc "A JSON Schema object for the arguments."
  @callback input_schema() :: map
  @callback available?(Agent.t()) :: boolean
  @callback call(Context.t(), args :: map) :: {:ok, String.t() | map} | {:error, String.t()}
end
