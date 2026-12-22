defmodule BreeWeb.Api.ConversationController do
  use BreeWeb, :controller

  alias Bree.{Agents, Conversations, Tasks}
  alias BreeWeb.Api.{EventStream, JSON}

  import BreeWeb.Api.Auth
  plug :require_scope, "write" when action in [:create, :message]

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  def create(conn, params) do
    {:ok, c} = Conversations.create(conn.assigns.scope, %{title: params["title"]})
    conn |> put_status(201) |> json(JSON.render(c))
  end

  def index(conn, _params) do
    json(conn, %{conversations: Enum.map(Conversations.list(conn.assigns.scope), &JSON.render/1)})
  end

  def show(conn, %{"id" => id}) do
    with {:ok, c} <- fetch(conn, id) do
      json(conn, JSON.render(c) |> Map.put(:tasks, Enum.map(Tasks.list(c.id), &JSON.render/1)))
    end
  end

  def message(conn, %{"id" => id} = params) do
    with {:ok, c} <- fetch(conn, id),
         {:ok, m} <- Conversations.say(conn.assigns.scope, c, params["body"] || "") do
      %{org: org, principal: principal} = conn.assigns.scope

      Bree.Activity.publish(org.id, "conversation.message", %{
        conversation_id: c.id,
        conversation: c.title,
        from: principal.name || principal.handle,
        text: String.slice(params["body"] || "", 0, 400)
      })

      conn |> put_status(202) |> json(%{message: JSON.render(m)})
    else
      {:error, %Ecto.Changeset{} = cs} ->
        conn |> put_status(422) |> json(%{errors: JSON.errors(cs)})

      other ->
        other
    end
  end

  def show_message(conn, %{"id" => id, "message_id" => message_id}) do
    with {:ok, c} <- fetch(conn, id) do
      case Agents.get_message(c.front_agent.id, message_id) do
        nil -> conn |> put_status(404) |> json(%{error: "not_found"})
        m -> json(conn, %{message: JSON.render(m)})
      end
    end
  end

  def events(conn, %{"id" => id}) do
    with {:ok, c} <- fetch(conn, id), do: EventStream.stream(conn, c.front_agent.id)
  end

  defp fetch(conn, id) do
    case Conversations.get(conn.assigns.scope, id) do
      {:ok, c} -> {:ok, c}
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not_found"})
    end
  end
end
