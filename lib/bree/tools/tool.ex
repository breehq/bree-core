defmodule Bree.Tools.Tool do
  @moduledoc """
  A tool the core offers to agents over MCP (ADR 0018). A tool says which kinds
  of agent get it, and may add a rule of its own over the caller's context,
  such as its organization or repository. Organizations' own restrictions are
  applied on top, by `Bree.Tools.Policy`.
  """

  alias Bree.Tools.Context

  @type agent_kind :: :front | :task | :run

  @callback name() :: String.t()
  @callback description() :: String.t()
  @doc "A JSON Schema object for the arguments."
  @callback input_schema() :: map
  @doc "The kinds of agent this tool is offered to."
  @callback agents() :: [agent_kind]
  @doc "A further rule over the caller's context. Without one, every agent of those kinds gets the tool."
  @callback available?(Context.t()) :: boolean
  @callback call(Context.t(), args :: map) :: {:ok, String.t() | map} | {:error, String.t()}

  @optional_callbacks available?: 1

  @doc "Whether `tool` is offered to the caller in `ctx`."
  def offered?(tool, %Context{agent: agent} = ctx) do
    agent.kind in Enum.map(tool.agents(), &Atom.to_string/1) and
      (not function_exported?(tool, :available?, 1) or tool.available?(ctx))
  end
end
