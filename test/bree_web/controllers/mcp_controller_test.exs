defmodule BreeWeb.MCPControllerTest do
  use BreeWeb.ConnCase, async: true

  @moduletag :capture_log

  import Ecto.Query
  alias Bree.Accounts.Organization
  alias Bree.Agents.Agent
  alias Bree.Audit.Event
  alias Bree.Conversations.Conversation
  alias Bree.{ActorJWT, Repo}

  setup do
    n = System.unique_integer([:positive])

    org =
      Repo.system(fn ->
        Repo.insert!(%Organization{name: "Acme", slug: "acme-#{n}", atespace: "acme-#{n}"})
      end)

    Repo.put_org(org.id)

    {_user, principal} = Bree.Fixtures.member!(org, "ann", "owner")
    repo = Bree.Fixtures.github!(org, principal)

    conv = Repo.insert!(%Conversation{org_id: org.id, created_by_id: principal.id})

    agent = fn kind, actor, status ->
      Repo.insert!(%Agent{
        org_id: org.id,
        conversation_id: conv.id,
        kind: kind,
        harness: "claude-code",
        actor_name: actor,
        status: status
      })
    end

    task_agent = fn actor, status ->
      agent = agent.("task", actor, status)

      Repo.insert!(%Bree.Tasks.Task{
        org_id: org.id,
        conversation_id: conv.id,
        agent_id: agent.id,
        requested_by_id: principal.id,
        repository_id: repo.id,
        ref: "refs/heads/main",
        commit: String.duplicate("c", 40),
        title: "t",
        intent: "i",
        status: "working"
      })

      agent
    end

    %{
      org: org,
      front: agent.("front", "front-1", "ready"),
      task: task_agent.("task-1", "ready"),
      deleted: task_agent.("task-2", "deleted")
    }
  end

  defp rpc(conn, ctx, actor, method, params \\ %{}) do
    conn
    |> put_req_header("authorization", "Bearer " <> ActorJWT.token(ctx.org.atespace, actor))
    |> put_req_header("content-type", "application/json")
    |> post("/mcp", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params}))
  end

  describe "authentication" do
    test "rejects a missing token", %{conn: conn} do
      conn = post(conn, "/mcp", %{jsonrpc: "2.0", id: 1, method: "ping"})
      assert %{"error" => %{"message" => "unauthorized"}} = json_response(conn, 401)
    end

    test "rejects an invalid token", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer nope")
        |> post("/mcp", %{jsonrpc: "2.0", id: 1, method: "ping"})

      assert %{"error" => %{"code" => -32001, "message" => "unauthorized"}} =
               json_response(conn, 401)
    end

    test "rejects an actor with no agent, or a deleted one", %{conn: conn} = ctx do
      assert conn |> rpc(ctx, "nobody", "ping") |> json_response(401)
      assert conn |> rpc(ctx, "task-2", "ping") |> json_response(401)
    end

    test "rejects an actor in another atespace", %{conn: conn} = ctx do
      token = ActorJWT.token("elsewhere", "front-1")

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> token)
        |> post("/mcp", %{jsonrpc: "2.0", id: 1, method: "ping"})

      assert json_response(conn, 401)
      assert ctx.front
    end
  end

  test "initialize negotiates the protocol version", %{conn: conn} = ctx do
    for {asked, answered} <- [
          {"2025-03-26", "2025-03-26"},
          {"2025-06-18", "2025-06-18"},
          {"2024-11-05", "2025-06-18"}
        ] do
      conn = rpc(conn, ctx, "front-1", "initialize", %{protocolVersion: asked, capabilities: %{}})

      assert %{
               "id" => 1,
               "result" => %{
                 "protocolVersion" => ^answered,
                 "capabilities" => %{"tools" => %{}},
                 "serverInfo" => %{"name" => "bree"}
               }
             } = json_response(conn, 200)
    end
  end

  test "notifications are accepted without a body", %{conn: conn} = ctx do
    conn =
      conn
      |> put_req_header("authorization", "Bearer " <> ActorJWT.token(ctx.org.atespace, "front-1"))
      |> post("/mcp", %{jsonrpc: "2.0", method: "notifications/initialized"})

    assert response(conn, 202) == ""
  end

  test "ping and unknown methods", %{conn: conn} = ctx do
    assert %{"result" => %{}} = conn |> rpc(ctx, "front-1", "ping") |> json_response(200)

    assert %{"error" => %{"code" => -32601}} =
             conn |> rpc(ctx, "front-1", "resources/list") |> json_response(200)
  end

  test "an unsupported protocol version header is refused", %{conn: conn} = ctx do
    conn =
      conn |> put_req_header("mcp-protocol-version", "1999-01-01") |> rpc(ctx, "front-1", "ping")

    assert json_response(conn, 400)
  end

  test "GET is not allowed", %{conn: conn} do
    assert conn |> get("/mcp") |> response(405)
  end

  test "tools/list shows only the tools available to the agent", %{conn: conn} = ctx do
    names = fn actor ->
      %{"result" => %{"tools" => tools}} =
        conn |> rpc(ctx, actor, "tools/list") |> json_response(200)

      tools |> Enum.map(& &1["name"]) |> Enum.sort()
    end

    assert names.("front-1") == ["front_only", "whoami"]
    assert names.("task-1") == ["whoami"]

    %{"result" => %{"tools" => [whoami]}} =
      conn |> rpc(ctx, "task-1", "tools/list") |> json_response(200)

    assert %{"description" => _, "inputSchema" => %{"type" => "object"}} = whoami
  end

  describe "tools/call" do
    test "returns the tool's result and audits it", %{conn: conn} = ctx do
      conn = rpc(conn, ctx, "task-1", "tools/call", %{name: "whoami", arguments: %{}})

      assert %{
               "result" => %{
                 "isError" => false,
                 "content" => [%{"type" => "text", "text" => text}]
               }
             } =
               json_response(conn, 200)

      assert Jason.decode!(text) == %{"kind" => "task", "id" => ctx.task.id}

      assert [%Event{action: "tool.call", outcome: "ok", data: data}] = audit(ctx, ctx.task)
      assert data == %{"tool" => "whoami", "outcome" => "ok"}
    end

    test "returns text results as they are", %{conn: conn} = ctx do
      conn =
        rpc(conn, ctx, "front-1", "tools/call", %{name: "front_only", arguments: %{title: "x"}})

      assert %{"result" => %{"isError" => false, "content" => [%{"text" => "got x"}]}} =
               json_response(conn, 200)
    end

    test "a tool's error is a result with isError", %{conn: conn} = ctx do
      conn =
        rpc(conn, ctx, "front-1", "tools/call", %{name: "front_only", arguments: %{title: "fail"}})

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => "it failed"}]}} =
               json_response(conn, 200)

      assert [%Event{outcome: "error", data: %{"error" => "it failed"}}] = audit(ctx, ctx.front)
    end

    test "an unknown or unavailable tool is a protocol error", %{conn: conn} = ctx do
      for name <- ["nope", "front_only"] do
        conn = rpc(conn, ctx, "task-1", "tools/call", %{name: name, arguments: %{title: "x"}})
        assert %{"error" => %{"code" => -32602}} = json_response(conn, 200)
      end

      assert [%Event{outcome: "error"}, %Event{outcome: "error"}] = audit(ctx, ctx.task)
    end

    test "missing or mistyped arguments are refused", %{conn: conn} = ctx do
      conn1 = rpc(conn, ctx, "front-1", "tools/call", %{name: "front_only", arguments: %{}})

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn1, 200)

      assert text =~ "missing required arguments: title"

      conn2 =
        rpc(conn, ctx, "front-1", "tools/call", %{
          name: "front_only",
          arguments: %{title: "x", count: "two"}
        })

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               json_response(conn2, 200)

      assert text =~ "wrong type: count"

      assert [%Event{outcome: "error"}, %Event{outcome: "error"}] = audit(ctx, ctx.front)
    end
  end

  defp audit(ctx, agent) do
    Repo.all(
      from e in Event,
        where: e.org_id == ^ctx.org.id and e.agent_id == ^agent.id,
        order_by: e.id
    )
  end
end
