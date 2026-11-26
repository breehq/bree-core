defmodule BreeWeb.PocController do
  @moduledoc "A throwaway dev page for trying conversations and tasks in a browser. Dev routes only."
  use BreeWeb, :controller

  alias Bree.Accounts

  def page(conn, _params) do
    conn
    |> put_resp_content_type("text/html")
    |> send_file(200, Application.app_dir(:bree, "priv/poc/index.html"))
  end

  def principals(conn, _params) do
    org = dev_org()
    import Ecto.Query

    people =
      Bree.Repo.with_org(org.id, fn ->
        Bree.Repo.all(
          from p in Accounts.Principal,
            where: p.org_id == ^org.id and p.kind == "human",
            order_by: p.name
        )
      end)

    json(conn, %{principals: Enum.map(people, &%{handle: &1.handle, name: &1.name})})
  end

  def token(conn, %{"handle" => handle} = params) do
    org = dev_org()
    Bree.Repo.with_org(org.id, fn -> issue(conn, org, handle, params) end)
  end

  defp issue(conn, org, handle, params) do
    principal =
      Accounts.get_principal_by_handle(org, handle) ||
        case Accounts.create_principal(org, %{
               kind: "human",
               handle: handle,
               name: params["name"] || String.capitalize(handle)
             }) do
          {:ok, p} -> p
          {:error, _} -> nil
        end

    case principal do
      nil ->
        conn |> put_status(422) |> json(%{error: "invalid handle"})

      p ->
        {:ok, token} = Accounts.issue_api_token(p, "poc page")
        json(conn, %{handle: p.handle, name: p.name, token: token})
    end
  end

  defp dev_org do
    Accounts.get_organization_by_slug("dev") ||
      elem(Accounts.create_organization(%{name: "Dev", slug: "dev", atespace: "bree-dev"}), 1)
  end
end
