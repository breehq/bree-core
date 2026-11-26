defmodule BreeWeb.Api.MemberController do
  @moduledoc "An organization's members."
  use BreeWeb, :controller

  alias BreeWeb.Api.JSON

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  def index(conn, _params) do
    json(conn, %{
      members: Enum.map(Bree.Organizations.members(conn.assigns.scope), &JSON.render/1)
    })
  end
end
