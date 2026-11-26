defmodule BreeWeb.Api.CurrentOrgController do
  @moduledoc "The organization a request names: whether it can run agents yet, and retrying when it can't."
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.{Models, Runtimes}
  alias BreeWeb.Api.{Errors, JSON}

  plug :require_scope, "setup" when action in [:retry]

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  def show(conn, _params) do
    %{org: org, principal: me} = conn.assigns.scope
    runtime = Runtimes.get(org.id)
    models = Models.list(conn.assigns.scope)
    envs = Bree.Environments.list(org.id)

    json(conn, %{
      organization: JSON.membership({org, me}),
      runtime: runtime_json(runtime),
      models: Enum.map(models, &JSON.render/1),
      environments: Enum.map(envs, &JSON.render/1),
      ready:
        runtime != nil and runtime.template != nil and models != [] and
          Enum.any?(envs, &(&1.template != nil))
    })
  end

  def retry(conn, _params) do
    %{org: org, principal: me} = conn.assigns.scope

    if me.role == "owner" do
      Runtimes.retry(org)
      json(conn, %{runtime: runtime_json(Runtimes.get(org.id)), result: "retrying"})
    else
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "only an owner of this organization can retry its runtime"
      )
    end
  end

  defp runtime_json(nil), do: %{status: "missing", error: nil}

  defp runtime_json(r),
    do: %{status: r.status, template: r.template, error: r.error, updated_at: r.updated_at}
end
