defmodule Bree.Tools.Tool do
  @moduledoc """
  A tool the core offers to agents over MCP (ADR 0018). A tool says which kinds
  of agent get it, what it needs from the organization (its catalog entry's
  `needs`), and may add a rule of its own over the caller's context, such as
  its repository. Organizations' own restrictions are applied on top, by
  `Bree.Tools.Policy`.
  """

  alias Bree.Catalog.Requirement
  alias Bree.Tools.Context

  @type agent_kind :: :front | :task | :run

  @typedoc """
  The tool's catalog entry (ADR 0013); what it does is its description.
  `when`: when to use it. `section`: the catalog section. `keywords`: words
  people and agents ask with that its description lacks. `needs`: what the
  organization must have set up; the tool is offered only while they're met.
  `always_load`: listed for the harness to load upfront, not on search.
  `cli` and `api`: what people use for the same thing.
  """
  @type catalog :: %{
          required(:section) => atom,
          required(:when) => String.t(),
          optional(:keywords) => [String.t()],
          optional(:needs) => [Requirement.t()],
          optional(:always_load) => boolean,
          optional(:cli) => [String.t()],
          optional(:api) => [String.t()]
        }

  @callback name() :: String.t()
  @doc "What it does, starting with the words an agent would search for."
  @callback description() :: String.t()
  @doc "The description for an agent that doesn't delegate (ADR 0040), when `description` isn't fit for one."
  @callback plain_description() :: String.t()
  @doc "A JSON Schema object for the arguments."
  @callback input_schema() :: map
  @doc "The kinds of agent this tool is offered to."
  @callback agents() :: [agent_kind]
  @callback catalog() :: catalog
  @doc "A further rule over the caller's context. Without one, every agent of those kinds gets the tool."
  @callback available?(Context.t()) :: boolean
  @callback call(Context.t(), args :: map) :: {:ok, String.t() | map} | {:error, String.t()}

  @optional_callbacks available?: 1, plain_description: 0

  @doc "Whether `tool` is offered to the caller in `ctx`."
  def offered?(tool, %Context{agent: agent} = ctx) do
    kind?(tool, agent.kind) and missing(tool, ctx) == [] and
      (not function_exported?(tool, :available?, 1) or tool.available?(ctx))
  end

  @doc "Whether agents of `kind` (a string) get `tool` at all."
  def kind?(tool, kind), do: kind in Enum.map(tool.agents(), &Atom.to_string/1)

  @doc "The tool's requirements the caller's organization hasn't met."
  def missing(tool, %Context{} = ctx) do
    where = where(ctx)
    Enum.reject(Map.get(tool.catalog(), :needs, []), &Requirement.met?(&1, where))
  end

  @doc "Where requirements are checked for the caller in `ctx`."
  def where(%Context{agent: agent, org: org, repository: repo}),
    do: %{org_id: org && org.id, kind: agent.kind, repository: repo}
end
