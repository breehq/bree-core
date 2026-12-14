defmodule Bree.Tools.Extensions.ListExtensions do
  @moduledoc "The organization's installed extensions and what each does (ADR 0030)."
  @behaviour Bree.Tools.Tool

  alias Bree.Extensions
  alias Bree.Extensions.Manifest

  @impl true
  def name, do: "list_extensions"

  @impl true
  def description,
    do:
      "Extensions: lists the organization's extensions: status, what each subscribes to, its tools and schedules, the permissions it was approved for, its recent versions with their workers, how many of its workflow instances are parked, its workflow instances by status with the state they hold against its limits, and how long each type's idle workflow instances are kept. Also the extensions repository Bree deploys from, and its last deploy."

  @impl true
  def input_schema, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def catalog,
    do: %{
      section: :extensions,
      when:
        "To see which extensions are installed, what they do and whether their versions are live.",
      keywords: ["installed", "versions", "workers", "deploy", "hosting", "approval"],
      cli: ["bree extensions list", "bree extensions show <name>", "bree extensions hosting"],
      api: [
        "GET /api/v0/extensions",
        "GET /api/v0/extensions/:name",
        "GET /api/v0/extension-hosting"
      ]
    }

  @impl true
  def agents, do: [:front, :task]

  @impl true
  def call(ctx, _args) do
    scope = %Bree.Scope{org: ctx.org, principal: ctx.principal}
    list = Extensions.list(scope)

    label =
      Bree.Slack.Channels.labeler(
        ctx.org.id,
        for(%{version: v} <- list, v != nil, id <- Manifest.channels(v.permissions), do: id)
      )

    {:ok,
     %{
       "hosting" => hosting(scope),
       "extensions" =>
         for %{extension: e, version: v} <- list do
           %{
             "name" => e.name,
             "status" => e.status,
             "paused_reason" => e.paused_reason,
             "subscriptions" =>
               v &&
                 for(
                   a <- v.manifest["workflow_instances"],
                   s <- a["subscriptions"],
                   do:
                     "#{a["type"]}: #{s["source"]}/#{s["type"]}#{actions(s["actions"])}#{if s["start"], do: " (starts)", else: ""}"
                 ),
             "tools" => v && Enum.map(v.manifest["tools"], & &1["name"]),
             "schedules" => v && Enum.map(v.manifest["schedules"], &"#{&1["id"]}: #{&1["cron"]}"),
             "permissions" =>
               v &&
                 Enum.map(Manifest.describe(v.permissions, label), fn {a, d} -> "#{a}: #{d}" end),
             "versions" => versions(e),
             "parked_workflow_instances" =>
               length(Extensions.workflow_instances(e, %{status: "parked"})),
             "holdings" => holdings(e)
           }
         end
     }}
  end

  defp holdings(e) do
    u = Extensions.usage(e)

    %{
      "workflow_instances" => u.workflow_instances,
      "state_bytes" => u.state_bytes,
      "level" => u.level,
      "limits" => Map.drop(u.limits, [:defaults]),
      "idle_expiry_days" => Map.new(u.idle_expiry, &{&1.workflow_instance_type, &1.days})
    }
  end

  defp hosting(scope) do
    with %{} = h <- Extensions.Hosting.show(scope) do
      Map.take(h, [:repository, :environment, :status, :error, :head_commit])
    end
  end

  defp versions(e) do
    versions = Enum.take(Extensions.versions(e), 5)
    approvals = Bree.Extensions.Approvals.status(Enum.filter(versions, &(&1.status == "pending")))

    for v <- versions do
      worker = Bree.Repo.get_by(Bree.Extensions.HostedWorker, version_id: v.id)

      %{
        "digest" => v.digest,
        "status" => v.status,
        "origin" => v.origin,
        "worker" => worker && %{"status" => worker.status, "error" => worker.error},
        "approval" => approval(approvals[v.id]),
        "at" => v.inserted_at
      }
    end
  end

  defp approval(%{asked: asked, error: error}), do: %{"asked" => asked, "error" => error}
  defp approval(nil), do: nil

  defp actions(nil), do: ""
  defp actions(list), do: "." <> Enum.join(list, "|")
end
