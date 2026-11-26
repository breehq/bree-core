defmodule BreeWeb.ApiTest do
  use BreeWeb.ConnCase, async: false

  import Mox
  alias Bree.{Accounts, Repo}

  setup :set_mox_global

  setup %{conn: conn} do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)
    stub(Bree.SubstrateMock, :put_egress_policy, fn _, _, _ -> {:ok, %{}} end)
    stub(Bree.SubstrateMock, :suspend_actor, fn _, _, _ -> {:ok, %{}} end)
    stub(Bree.RunnerMock, :put_session, fn _, _ -> {:ok, %{}} end)

    {:ok, org} = Accounts.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {:ok, token} =
      Repo.with_org(org.id, fn ->
        {:ok, ada} = Accounts.create_principal(org, %{kind: "human", handle: "ada", name: "Ada"})
        Accounts.issue_api_token(ada, "test")
      end)

    {:ok, other} =
      Accounts.create_organization(%{name: "Other", slug: "other", atespace: "other"})

    {:ok, eve_token} =
      Repo.with_org(other.id, fn ->
        {:ok, eve} =
          Accounts.create_principal(other, %{kind: "human", handle: "eve", name: "Eve"})

        Accounts.issue_api_token(eve, "test")
      end)

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Bree.Agents.ServerSupervisor),
          do: DynamicSupervisor.terminate_child(Bree.Agents.ServerSupervisor, pid)
    end)

    %{conn: conn, auth: "Bearer " <> token, eve_auth: "Bearer " <> eve_token}
  end

  defp api(conn, auth), do: put_req_header(conn, "authorization", auth)

  test "requires a valid token", %{conn: conn} do
    assert conn |> get("/api/v0/conversations") |> json_response(401)
    assert conn |> api("Bearer bree_nope") |> get("/api/v0/conversations") |> json_response(401)
  end

  test "creates a conversation and queues a message for its front agent", %{
    conn: conn,
    auth: auth
  } do
    stub(Bree.RunnerMock, :start_turn, fn _, %{turn_id: id} ->
      {:ok, %{"turn_id" => id, "state" => "running"}}
    end)

    stub(Bree.RunnerMock, :stream_events, fn _, _, _, _ -> Process.sleep(20) && :ok end)

    c = conn |> api(auth) |> post("/api/v0/conversations", %{title: "Hi"}) |> json_response(201)
    assert %{"front_agent" => %{"kind" => "front"}, "title" => "Hi"} = c

    r =
      conn
      |> api(auth)
      |> post("/api/v0/conversations/#{c["id"]}/messages", %{body: "hello"})
      |> json_response(202)

    assert %{
             "message" => %{"source" => "human", "body" => "hello"},
             "turn" => %{"status" => "queued"}
           } = r

    assert %{"tasks" => []} =
             conn |> api(auth) |> get("/api/v0/conversations/#{c["id"]}") |> json_response(200)
  end

  test "another organization's conversation is not found", %{
    conn: conn,
    auth: auth,
    eve_auth: eve_auth
  } do
    c = conn |> api(auth) |> post("/api/v0/conversations", %{}) |> json_response(201)
    assert conn |> api(eve_auth) |> get("/api/v0/conversations/#{c["id"]}") |> json_response(404)

    assert conn
           |> api(eve_auth)
           |> post("/api/v0/conversations/#{c["id"]}/messages", %{body: "x"})
           |> json_response(404)

    assert %{"conversations" => []} =
             conn |> api(eve_auth) |> get("/api/v0/conversations") |> json_response(200)
  end

  test "an empty message is rejected", %{conn: conn, auth: auth} do
    c = conn |> api(auth) |> post("/api/v0/conversations", %{}) |> json_response(201)

    assert %{"errors" => %{"body" => _}} =
             conn
             |> api(auth)
             |> post("/api/v0/conversations/#{c["id"]}/messages", %{body: ""})
             |> json_response(422)
  end
end
