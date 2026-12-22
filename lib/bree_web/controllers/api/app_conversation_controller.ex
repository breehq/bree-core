defmodule BreeWeb.Api.AppConversationController do
  @moduledoc """
  What an app's access token reaches (ADR 0039): its one conversation, the
  messages and events in it, and a link for its person.
  """
  use BreeWeb, :controller

  alias Bree.{Agents, Conversations}
  alias Bree.Apps.{Links, Tokens}
  alias BreeWeb.Api.{Errors, EventStream, JSON}
  alias BreeWeb.Plugs.AppAuth
  alias BreeWeb.URLs

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.app_auth.org.id, fn -> super(conn, opts) end)

  def show(conn, _params) do
    c = conversation(conn)

    runs =
      c.front_agent.id
      |> Agents.recent_runs(100)
      |> JSON.runs()
      |> Enum.map(&Map.drop(&1, [:error, :stop_reason]))

    json(
      conn,
      c
      |> JSON.render()
      |> Map.put(:resource, %{id: c.app_resource, audience: c.app_audience})
      |> Map.put(:runs, runs)
    )
  end

  def message(conn, params) do
    %{principal: principal} = auth = conn.assigns.app_auth
    c = conversation(conn)
    source = if principal.kind == "app", do: "app", else: "human"
    body = params["body"] || ""

    sent =
      Tokens.while_alive(auth, fn ->
        Agents.send_message(c.front_agent, principal, body, source,
          via: "app",
          context: params["context"]
        )
      end)

    case sent do
      {:ok, m} ->
        %{org: org, app: app} = conn.assigns.app_auth

        Bree.Activity.publish(org.id, "app.message", %{
          conversation_id: c.id,
          app: app.name,
          from: principal.name,
          bytes: byte_size(m.body)
        })

        conn |> put_status(202) |> json(%{message: JSON.render(m)})

      {:error, %Ecto.Changeset{} = cs} ->
        conn |> put_status(422) |> json(%{errors: JSON.errors(cs)})

      {:error, :revoked} ->
        AppAuth.unauthenticated(conn)
    end
  end

  def events(conn, _params) do
    auth = conn.assigns.app_auth

    EventStream.stream(conn, conversation(conn).front_agent.id,
      until: auth.token.expires_at,
      alive?: fn -> Tokens.alive?(auth) end
    )
  end

  def link(conn, _params) do
    case Links.create(conn.assigns.app_auth) do
      {:ok, token, expires_in} ->
        json(conn, %{link_url: URLs.base(conn) <> "/app-link/" <> token, expires_in: expires_in})

      {:error, :already_linked} ->
        Errors.send_error(conn, 409, "already_linked", "this person is already linked")

      {:error, :not_a_person} ->
        Errors.send_error(conn, 422, "invalid", "there's no person to link")
    end
  end

  defp conversation(conn) do
    %{org: org, token: token} = conn.assigns.app_auth
    Conversations.of_app(org.id, token.conversation_id)
  end
end
