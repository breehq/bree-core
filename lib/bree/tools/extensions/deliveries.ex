defmodule Bree.Tools.Extensions.Deliveries do
  @moduledoc "An extension's recent deliveries and their calls, for debugging it (ADR 0030)."
  @behaviour Bree.Tools.Tool

  import Ecto.Query
  alias Bree.{Extensions, Repo}
  alias Bree.Extensions.{WorkflowInstance, Delivery, Journal}

  @impl true
  def name, do: "extension_deliveries"

  @impl true
  def description,
    do:
      "Extension deliveries: what an extension did: its workflow instances (or one, by key) and their recent deliveries with any error. When you work for an owner, also each workflow instance's state and the calls each delivery made. Use it to debug an extension or see why a workflow instance is parked."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "extension" => %{"type" => "string"},
        "key" => %{
          "type" => "string",
          "description" =>
            "a workflow instance's key; omit for the most recent workflow instances"
        },
        "failed_only" => %{"type" => "boolean"}
      },
      "required" => ["extension"]
    }

  @impl true
  def catalog,
    do: %{
      section: :extensions,
      when: "To debug an extension: what it did, what failed, why a workflow instance is parked.",
      keywords: ["debug", "failed", "error", "parked", "workflow instance", "logs"],
      cli: [
        "bree extensions workflow-instances <name>",
        "bree extensions workflow-instance <id>"
      ],
      api: [
        "GET /api/v0/extensions/:name/workflow-instances",
        "GET /api/v0/workflow-instances/:id"
      ]
    }

  @impl true
  def agents, do: [:front, :task]

  @impl true
  def call(%{principal: nil}, _),
    do: {:error, "no one has sent you work, so there is no one to look as"}

  def call(ctx, %{"extension" => name} = args) do
    scope = %Bree.Scope{org: ctx.org, principal: ctx.principal}
    # State and calls can quote private repositories and secret-backed answers.
    owner? = ctx.principal.role == "owner"

    case Extensions.get(scope, name) do
      nil ->
        {:error, "no extension #{name}"}

      e ->
        instances =
          case args["key"] do
            nil ->
              Repo.all(
                from a in WorkflowInstance,
                  where: a.extension_id == ^e.id,
                  order_by: [desc: a.updated_at],
                  limit: 10
              )

            key ->
              Repo.all(
                from a in WorkflowInstance,
                  where: a.extension_id == ^e.id and a.key == ^key,
                  limit: 3
              )
          end

        {:ok,
         %{
           "workflow_instances" =>
             for a <- instances do
               deliveries =
                 Repo.all(
                   from d in Delivery,
                     where: d.workflow_instance_id == ^a.id,
                     order_by: [desc: d.position],
                     limit: 20
                 )
                 |> Enum.filter(&(!args["failed_only"] or &1.last_error != nil))

               %{
                 "type" => a.type,
                 "key" => a.key,
                 "status" => a.status,
                 "parked_reason" => a.parked_reason,
                 "state" => if(owner?, do: a.state),
                 "deliveries" =>
                   Enum.map(deliveries, fn d ->
                     %{
                       "kind" => d.kind,
                       "subscription" => d.subscription || d.wait || d.timer,
                       "status" => d.status,
                       "attempts" => d.attempts,
                       "error" => d.last_error,
                       "calls" =>
                         if(owner?,
                           do:
                             Enum.map(
                               Journal.calls(d.id),
                               &"#{&1.seq}. #{&1.action} (#{&1.status})"
                             )
                         )
                     }
                   end)
               }
             end
         }}
    end
  end
end
