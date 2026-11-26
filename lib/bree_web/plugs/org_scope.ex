defmodule BreeWeb.Plugs.OrgScope do
  @moduledoc """
  Resolves the organization a user's request names in the `bree-org` header
  (its slug) to their membership there, and assigns `:scope`. A principal's
  API token already carries its scope.
  """
  import Plug.Conn
  import BreeWeb.Api.Errors

  def init(opts), do: opts

  def call(%{assigns: %{scope: _}} = conn, _opts), do: conn

  def call(%{assigns: %{auth: %{user: user}}} = conn, _opts) when user != nil do
    case get_req_header(conn, "bree-org") do
      [slug | _] when slug != "" ->
        case Bree.Organizations.scope_for(user, slug) do
          {:ok, scope} ->
            assign(conn, :scope, scope)

          {:error, :not_a_member} ->
            send_error(
              conn,
              404,
              "not_found",
              "you aren't a member of an organization \"#{slug}\""
            )
        end

      _ ->
        send_error(
          conn,
          400,
          "org_required",
          "name an organization: --org <slug>, or see: bree orgs list"
        )
    end
  end
end
