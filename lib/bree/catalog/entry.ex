defmodule Bree.Catalog.Entry do
  @moduledoc """
  One capability in the catalog (ADR 0013). `type` is `:tool` (a platform
  tool, from its module), `:capability` (something people do through the CLI
  and the API) or `:procedure` (multi-step know-how, also served as a skill).
  `agents` are the kinds of agent that can do it themselves; `[]` means people do it.
  """

  @enforce_keys [:id, :type, :section, :title, :what]
  defstruct [
    :id,
    :type,
    :section,
    :title,
    :what,
    :when,
    :tool,
    :steps,
    needs: [],
    agents: [],
    always_load: false,
    keywords: [],
    cli: [],
    api: [],
    files: []
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          type: :tool | :capability | :procedure,
          section: atom,
          title: String.t(),
          what: String.t(),
          when: String.t() | nil,
          tool: module | nil,
          steps: String.t() | nil,
          needs: [Bree.Catalog.Requirement.t()],
          agents: [Bree.Tools.Tool.agent_kind()],
          always_load: boolean,
          keywords: [String.t()],
          cli: [String.t()],
          api: [String.t()],
          files: [String.t()]
        }
end
