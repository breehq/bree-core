defmodule BreeWeb.Api.TaskController do
  @moduledoc "Drilling into a task: its status, its live events, and steering it directly."
  use BreeWeb, :controller

  alias Bree.Tasks
  alias BreeWeb.Api.{EventStream, JSON}

  import BreeWeb.Api.Auth
  plug :require_scope, "write" when action in [:message, :cancel]

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  def show(conn, %{"id" => id}) do
    with {:ok, task} <- fetch(conn, id), do: json(conn, Tasks.status(task))
  end

  def message(conn, %{"id" => id} = params) do
    with {:ok, task} <- fetch(conn, id) do
      case Tasks.message(task, conn.assigns.scope.principal, params["body"] || "", "human") do
        {:ok, %{message: m, turn: t}} ->
          conn |> put_status(202) |> json(%{message: JSON.render(m), turn: JSON.render(t)})

        {:error, :cancelled} ->
          conn |> put_status(409) |> json(%{error: "cancelled"})

        {:error, cs} ->
          conn |> put_status(422) |> json(%{errors: JSON.errors(cs)})
      end
    end
  end

  def cancel(conn, %{"id" => id}) do
    with {:ok, task} <- fetch(conn, id),
         {:ok, task} <- Tasks.cancel(task, conn.assigns.scope.principal) do
      json(conn, JSON.render(task))
    end
  end

  def events(conn, %{"id" => id}) do
    with {:ok, task} <- fetch(conn, id), do: EventStream.stream(conn, task.agent_id)
  end

  defp fetch(conn, id) do
    %{org: org, principal: principal} = conn.assigns.scope

    with {:ok, task} <- Tasks.get(org.id, id),
         true <- Tasks.visible?(task, principal) do
      {:ok, task}
    else
      _ -> conn |> put_status(404) |> json(%{error: "not_found"})
    end
  end
end
