defmodule Bree.Tools.Extensions.Deliveries do
  @moduledoc "An extension's recent deliveries and their calls, for debugging it (ADR 0030)."
  @behaviour Bree.Tools.Tool

  import Ecto.Query
  alias Bree.{Extensions, Repo}
  alias Bree.Extensions.{Actor, Delivery, Journal}

  @impl true
  def name, do: "extension_deliveries"

  @impl true
  def description,
    do:
      "Shows what an extension did: its actors (or one, by key) with their state, and their recent deliveries with the calls each made and any error. Use it to debug an extension or see why an actor is parked."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "extension" => %{"type" => "string"},
        "key" => %{
          "type" => "string",
          "description" => "an actor's key; omit for the most recent actors"
        },
        "failed_only" => %{"type" => "boolean"}
      },
      "required" => ["extension"]
    }

  @impl true
  def agents, do: [:front, :task]

  @impl true
  def call(ctx, %{"extension" => name} = args) do
    scope = %Bree.Scope{org: ctx.org, principal: ctx.principal}

    case Extensions.get(scope, name) do
      nil ->
        {:error, "no extension #{name}"}

      e ->
        actors =
          case args["key"] do
            nil ->
              Repo.all(
                from a in Actor,
                  where: a.extension_id == ^e.id,
                  order_by: [desc: a.updated_at],
                  limit: 10
              )

            key ->
              Repo.all(
                from a in Actor, where: a.extension_id == ^e.id and a.key == ^key, limit: 3
              )
          end

        {:ok,
         %{
           "actors" =>
             for a <- actors do
               deliveries =
                 Repo.all(
                   from d in Delivery,
                     where: d.actor_id == ^a.id,
                     order_by: [desc: d.position],
                     limit: 20
                 )
                 |> Enum.filter(&(!args["failed_only"] or &1.last_error != nil))

               %{
                 "type" => a.type,
                 "key" => a.key,
                 "status" => a.status,
                 "parked_reason" => a.parked_reason,
                 "state" => a.state,
                 "deliveries" =>
                   Enum.map(deliveries, fn d ->
                     %{
                       "kind" => d.kind,
                       "subscription" => d.subscription || d.wait || d.timer,
                       "status" => d.status,
                       "attempts" => d.attempts,
                       "error" => d.last_error,
                       "calls" =>
                         Enum.map(Journal.calls(d.id), &"#{&1.seq}. #{&1.action} (#{&1.status})")
                     }
                   end)
               }
             end
         }}
    end
  end
end
