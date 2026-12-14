defmodule BreeWeb.Api.CatalogController do
  @moduledoc """
  The capability catalog (ADR 0013): every entry, the organization's MCP
  servers included, or those answering `q`, each with every kind of agent's
  status in the organization when acting for the caller.
  """
  use BreeWeb, :controller

  alias Bree.Catalog

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  def index(conn, params) do
    %{org: org, principal: principal} = conn.assigns.scope
    entries = Catalog.entries_for(org)
    q = String.trim(params["q"] || "")
    found = if q == "", do: entries, else: Catalog.search(q, entries)

    json(conn, %{
      entries: Enum.map(found, &Catalog.for_people(&1, org, principal)),
      sections: for({s, about} <- Catalog.sections(), do: %{name: s, about: about})
    })
  end
end
