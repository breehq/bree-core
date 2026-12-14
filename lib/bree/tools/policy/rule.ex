defmodule Bree.Tools.Policy.Rule do
  @moduledoc """
  A rule over tool calls (ADR 0018): for the tools `tool` names (an exact
  name, `<server>__*`, or `*`), in the context its conditions describe, the
  call is allowed, denied, or asked about. An empty condition matches any
  value; `extension` is whether an extension started the agent, nil for
  either. An `ask` rule says who decides (`person`, the one the agent acts
  for, by default; or `owners`) and how long the call waits.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "tool_policy_rules" do
    field :org_id, :binary_id
    field :tool, :string
    field :outcome, :string
    field :kinds, {:array, :string}, default: []
    field :repositories, {:array, :string}, default: []
    field :environments, {:array, :string}, default: []
    field :roles, {:array, :string}, default: []
    field :surfaces, {:array, :string}, default: []
    field :extension, :boolean
    field :approvers, :string
    field :timeout_seconds, :integer
    field :created_by_id, :binary_id
    timestamps()
  end

  @doc "How specific it is: the tool pattern first (exact 2, `<server>__*` 1, `*` 0), then its conditions."
  def specificity(%__MODULE__{} = r) do
    tool =
      cond do
        r.tool == "*" -> 0
        String.ends_with?(r.tool, "__*") -> 1
        true -> 2
      end

    conditions =
      Enum.count([r.kinds, r.repositories, r.environments, r.roles, r.surfaces], &(&1 != [])) +
        if(is_nil(r.extension), do: 0, else: 1)

    {tool, conditions}
  end

  @doc "Whether a tool pattern names `tool`."
  def names?("*", _tool), do: true

  def names?(pattern, tool) do
    if String.ends_with?(pattern, "__*"),
      do: String.starts_with?(tool, String.trim_trailing(pattern, "*")),
      else: pattern == tool
  end

  @doc "Whether it applies to a call of `tool` with these facts."
  def applies?(%__MODULE__{} = r, tool, facts) do
    names?(r.tool, tool) and
      within?(r.kinds, facts.kind) and
      within?(r.repositories, facts.repository) and
      within?(r.environments, facts.environment) and
      within?(r.roles, facts.role) and
      within?(r.surfaces, facts.surface) and
      (is_nil(r.extension) or r.extension == facts.extension)
  end

  defp within?([], _), do: true
  defp within?(list, value), do: value != nil and value in list
end
