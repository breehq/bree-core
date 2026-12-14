defmodule BreeWeb.Api.ExtensionController do
  @moduledoc """
  An organization's extensions (ADR 0030), for people: what's installed and
  what it may do, registering a worker, approving or declining what a
  version needs, pausing, the workflow instances and their deliveries, and parked
  workflow instances. Approving needs a person's token with the setup scope: agents
  have none.
  """
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  import Ecto.Query
  alias Bree.{Extensions, Repo}

  alias Bree.Extensions.{
    WorkflowInstance,
    Approvals,
    Catalog,
    Delivery,
    Journal,
    Manifest,
    Version
  }

  alias BreeWeb.Api.Errors

  plug :require_scope,
       "setup"
       when action in [
              :create,
              :approve,
              :decline,
              :pause,
              :resume,
              :unpark,
              :limits,
              :prune,
              :hosting_set,
              :hosting_off
            ]

  def action(conn, opts),
    do: Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  def index(conn, _params) do
    list = Extensions.list(conn.assigns.scope)
    label = label(conn, Enum.map(list, & &1.version))

    json(conn, %{
      extensions: Enum.map(list, fn %{extension: e, version: v} -> summary(e, v, label) end)
    })
  end

  def show(conn, %{"name" => name}) do
    case Extensions.get(conn.assigns.scope, name) do
      nil ->
        Errors.send_error(conn, 404, "not_found", "no extension #{name}")

      e ->
        v = Extensions.active_version(e)
        versions = Extensions.versions(e)
        label = label(conn, versions)
        pending = Enum.filter(versions, &(&1.status == "pending"))
        approvals = Approvals.status(pending)

        json(conn, %{
          extension:
            Map.merge(summary(e, v, label), %{
              versions:
                Enum.map(versions, fn x ->
                  case Map.fetch(approvals, x.id) do
                    {:ok, a} ->
                      version(x, label)
                      |> Map.put(:approval, %{
                        asked: a.asked,
                        error: a.error,
                        new: lines(Manifest.new_approval(x.manifest, v && v.manifest, label))
                      })

                    _ ->
                      version(x, label)
                  end
                end),
              manifest: v && v.manifest,
              parked: Enum.map(Extensions.workflow_instances(e, %{status: "parked"}), &instance/1)
            })
            |> Map.merge(holdings(e))
        })
    end
  end

  # What the extension holds against its ceilings, and its idle periods (ADR 0034).
  defp holdings(e) do
    u = Extensions.usage(e)

    %{
      limits: u.limits,
      idle_expiry: u.idle_expiry,
      usage: Map.drop(u, [:limits, :idle_expiry])
    }
  end

  def limits(conn, %{"name" => name} = params) do
    case Extensions.Limits.put(
           conn.assigns.scope,
           name,
           Map.take(params, ["max_workflow_instances", "max_state_bytes"])
         ) do
      {:ok, _e} ->
        show(conn, %{"name" => name})

      {:error, :not_found} ->
        Errors.send_error(conn, 404, "not_found", "no extension #{name}")

      {:error, :not_an_owner} ->
        Errors.send_error(
          conn,
          403,
          "forbidden",
          "only an owner can change an extension's limits"
        )

      {:error, message} when is_binary(message) ->
        Errors.send_error(conn, 422, "invalid", message)
    end
  end

  def prune(conn, %{"name" => name} = params) do
    case Extensions.Idle.prune(conn.assigns.scope, name, params["idle_over_seconds"]) do
      {:ok, n} ->
        json(conn, %{pruned: n})

      {:error, :not_found} ->
        Errors.send_error(conn, 404, "not_found", "no extension #{name}")

      {:error, :not_an_owner} ->
        Errors.send_error(conn, 403, "forbidden", "only an owner can prune workflow instances")

      {:error, message} when is_binary(message) ->
        Errors.send_error(conn, 422, "invalid", message)
    end
  end

  def create(conn, %{"url" => url, "secret" => secret})
      when is_binary(url) and is_binary(secret) do
    case Extensions.register_url(conn.assigns.scope, url, secret) do
      {:ok, v, _new} ->
        active = Extensions.active_version(Repo.get!(Bree.Extensions.Extension, v.extension_id))
        label = label(conn, [v, active])
        new = Manifest.new_approval(v.manifest, active && active.manifest, label)
        json(conn, %{version: version(v, label), new_permissions: lines(new)})

      {:error, :url_workers_disabled} ->
        Errors.send_error(
          conn,
          403,
          "disabled",
          "this install doesn't allow workers registered by URL"
        )

      {:error, :not_an_owner} ->
        Errors.send_error(conn, 403, "forbidden", "only an owner can register an extension")

      {:error, message} when is_binary(message) ->
        Errors.send_error(conn, 422, "invalid", message)
    end
  end

  def create(conn, _params),
    do: Errors.send_error(conn, 400, "invalid", "url and secret are required")

  def hosting(conn, _params) do
    case Extensions.Hosting.show(conn.assigns.scope) do
      nil -> json(conn, %{hosting: nil})
      shown -> json(conn, %{hosting: Map.put(shown, :waiting, waiting(conn.assigns.scope))})
    end
  end

  # Versions waiting for an owner, with who was asked or why nobody was.
  defp waiting(scope) do
    pending =
      Repo.all(
        from v in Version,
          join: e in Bree.Extensions.Extension,
          on: e.id == v.extension_id,
          where: v.org_id == ^scope.org.id and v.status == "pending",
          order_by: [e.name, v.inserted_at],
          select: {e.name, v}
      )

    approvals = Approvals.status(Enum.map(pending, &elem(&1, 1)))

    for {name, v} <- pending do
      %{
        extension: name,
        version_id: v.id,
        version: v.digest,
        asked: approvals[v.id].asked,
        error: approvals[v.id].error
      }
    end
  end

  def hosting_set(conn, %{"repository" => path} = params) when is_binary(path) do
    case Extensions.Hosting.configure(
           conn.assigns.scope,
           path,
           params["environment"] || "extensions"
         ) do
      {:ok, _host} ->
        json(conn, %{hosting: Extensions.Hosting.show(conn.assigns.scope)})

      {:error, :not_an_owner} ->
        Errors.send_error(conn, 403, "forbidden", "only an owner, in person, can set this")

      {:error, :not_found} ->
        Errors.send_error(conn, 404, "not_found", "no connected repository #{path}")

      {:error, :ambiguous} ->
        Errors.send_error(
          conn,
          409,
          "conflict",
          "#{path} names more than one repository; add its host"
        )

      {:error, message} when is_binary(message) ->
        Errors.send_error(conn, 422, "invalid", message)
    end
  end

  def hosting_set(conn, _params),
    do: Errors.send_error(conn, 400, "invalid", "repository is required")

  def hosting_off(conn, _params) do
    case Extensions.Hosting.disable(conn.assigns.scope) do
      :ok ->
        json(conn, %{hosting: nil})

      {:error, :not_found} ->
        Errors.send_error(conn, 404, "not_found", "no extensions repository is set")

      {:error, :not_an_owner} ->
        Errors.send_error(conn, 403, "forbidden", "only an owner, in person, can do this")
    end
  end

  def approve(conn, %{"id" => id}), do: decide(conn, id, &Extensions.approve/2)
  def decline(conn, %{"id" => id}), do: decide(conn, id, &Extensions.decline/2)

  defp decide(conn, id, fun) do
    case fun.(conn.assigns.scope, id) do
      {:ok, v} ->
        json(conn, %{version: version(v, label(conn, [v]))})

      {:error, :not_found} ->
        Errors.send_error(conn, 404, "not_found", "no version #{id}")

      {:error, :not_an_owner} ->
        Errors.send_error(conn, 403, "forbidden", "only an owner, in person, can decide")

      {:error, {:not_pending, s}} ->
        Errors.send_error(conn, 409, "conflict", "the version is #{s}, not pending")
    end
  end

  def pause(conn, %{"name" => name}), do: toggle(conn, Extensions.pause(conn.assigns.scope, name))

  def resume(conn, %{"name" => name}),
    do: toggle(conn, Extensions.resume(conn.assigns.scope, name))

  defp toggle(conn, {:ok, e}) do
    v = Extensions.active_version(e)
    json(conn, %{extension: summary(e, v, label(conn, [v]))})
  end

  defp toggle(conn, {:error, :not_found}),
    do: Errors.send_error(conn, 404, "not_found", "no such extension")

  def workflow_instances(conn, %{"name" => name} = params) do
    case Extensions.get(conn.assigns.scope, name) do
      nil ->
        Errors.send_error(conn, 404, "not_found", "no extension #{name}")

      e ->
        json(conn, %{
          workflow_instances:
            Enum.map(
              Extensions.workflow_instances(e, %{status: params["status"], type: params["type"]}),
              &instance/1
            )
        })
    end
  end

  def workflow_instance(conn, %{"id" => _}) when conn.assigns.scope.principal.role != "owner",
    do:
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "a workflow instance's state and calls are for owners"
      )

  def workflow_instance(conn, %{"id" => id}) do
    case Ecto.UUID.cast(id)
         |> then(fn
           {:ok, id} -> Repo.get(WorkflowInstance, id)
           _ -> nil
         end) do
      nil ->
        Errors.send_error(conn, 404, "not_found", "no workflow instance #{id}")

      a ->
        json(conn, %{
          workflow_instance: Map.put(instance(a), :state, a.state),
          deliveries: Enum.map(Extensions.deliveries(a), &delivery/1)
        })
    end
  end

  def unpark(conn, %{"id" => id} = params) do
    case Extensions.unpark(conn.assigns.scope, id, skip: params["skip"] in [true, "true"]) do
      {:ok, a} ->
        json(conn, %{workflow_instance: instance(a)})

      {:error, :not_parked} ->
        Errors.send_error(conn, 409, "conflict", "the workflow instance isn't parked")

      {:error, :not_found} ->
        Errors.send_error(conn, 404, "not_found", "no workflow instance #{id}")

      {:error, :not_an_owner} ->
        Errors.send_error(conn, 403, "forbidden", "only an owner can unpark")
    end
  end

  def event_types(conn, _params),
    do:
      json(conn, %{types: Catalog.types(conn.assigns.scope.org.id, conn.assigns.scope.principal)})

  def event_samples(conn, %{"source" => source, "type" => type} = params) do
    org = conn.assigns.scope.org.id
    p = conn.assigns.scope.principal

    json(conn, %{
      samples:
        Catalog.samples(org, p, source, type,
          action: params["action"],
          limit: int(params["limit"])
        ),
      shape:
        Catalog.shape(org, p, source, type)
        |> Enum.map(fn {path, kind} -> %{path: path, type: kind} end)
    })
  end

  def event_samples(conn, _),
    do: Errors.send_error(conn, 400, "invalid", "source and type are required")

  defp int(nil), do: nil

  defp int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp int(n), do: n

  defp label(conn, versions) do
    ids = for v <- versions, v != nil, id <- Manifest.channels(v.permissions), uniq: true, do: id
    Bree.Slack.Channels.labeler(conn.assigns.scope.org.id, ids)
  end

  defp summary(e, v, label) do
    %{
      name: e.name,
      status: e.status,
      paused_reason: e.paused_reason,
      version: v && v.digest,
      sdk: v && v.manifest["sdk"],
      permissions: v && lines(Manifest.describe(v.permissions, label)),
      subscriptions:
        v &&
          for(
            a <- v.manifest["workflow_instances"],
            s <- a["subscriptions"],
            do: %{
              workflow_instance_type: a["type"],
              id: s["id"],
              source: s["source"],
              type: s["type"],
              actions: s["actions"],
              start: s["start"]
            }
          ),
      tools: v && Enum.map(v.manifest["tools"], & &1["name"]),
      schedules: v && Enum.map(v.manifest["schedules"], &%{id: &1["id"], cron: &1["cron"]}),
      connectors: v && Enum.map(v.manifest["connectors"], & &1["name"])
    }
  end

  defp version(%Version{} = v, label),
    do: %{
      id: v.id,
      digest: v.digest,
      status: v.status,
      origin: v.origin,
      build_id: v.build_id,
      merged_by_id: v.merged_by_id,
      permissions: lines(Manifest.describe(v.permissions, label)),
      approved_at: v.approved_at,
      inserted_at: v.inserted_at
    }

  defp lines(pairs), do: Enum.map(pairs, fn {area, detail} -> %{area: area, detail: detail} end)

  defp instance(a),
    do: %{
      id: a.id,
      type: a.type,
      key: a.key,
      status: a.status,
      parked_reason: a.parked_reason,
      updated_at: a.updated_at
    }

  defp delivery(%Delivery{} = d),
    do: %{
      id: d.id,
      kind: d.kind,
      subscription: d.subscription,
      wait: d.wait,
      timer: d.timer,
      status: d.status,
      attempts: d.attempts,
      last_error: d.last_error,
      event_id: d.event_id,
      summary: d.summary,
      calls: Journal.calls(d.id),
      inserted_at: d.inserted_at,
      finished_at: d.finished_at
    }
end
