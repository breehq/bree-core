defmodule BreeWeb.MCPControllerTest do
  use BreeWeb.ConnCase, async: true

  @moduletag :capture_log

  import Ecto.Query
  alias Bree.Accounts.Organization
  alias Bree.Agents.Agent
  alias Bree.Audit.Event
  alias Bree.Conversations.Conversation
  alias Bree.{SandboxJWT, Repo}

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

    agent = fn kind, sandbox, status ->
      Repo.insert!(%Agent{
        org_id: org.id,
        conversation_id: conv.id,
        kind: kind,
        harness: "claude-code",
        sandbox_name: sandbox,
        status: status
      })
    end

    task_agent = fn sandbox, status ->
      agent = agent.("task", sandbox, status)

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
      task: task_agent.("task-1", "ready")
    }
  end

  defp rpc(conn, ctx, sandbox, method, params \\ %{}) do
    conn
    |> put_req_header("authorization", "Bearer " <> SandboxJWT.token(ctx.org.atespace, sandbox))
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

    test "rejects a sandbox with no agent", %{conn: conn} = ctx do
      assert conn |> rpc(ctx, "nobody", "ping") |> json_response(401)
    end

    test "rejects a sandbox in another atespace", %{conn: conn} = ctx do
      token = SandboxJWT.token("elsewhere", "front-1")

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
      |> put_req_header(
        "authorization",
        "Bearer " <> SandboxJWT.token(ctx.org.atespace, "front-1")
      )
      |> post("/mcp", %{jsonrpc: "2.0", method: "notifications/initialized"})

    assert response(conn, 202) == ""
  end

  test "ping and unknown methods", %{conn: conn} = ctx do
    assert %{"result" => %{}} = conn |> rpc(ctx, "front-1", "ping") |> json_response(200)

    assert %{"error" => %{"code" => -32601}} =
             conn |> rpc(ctx, "front-1", "prompts/list") |> json_response(200)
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
    names = fn sandbox ->
      %{"result" => %{"tools" => tools}} =
        conn |> rpc(ctx, sandbox, "tools/list") |> json_response(200)

      tools |> Enum.map(& &1["name"]) |> Enum.sort()
    end

    assert names.("front-1") == ["bree_help", "front_only", "whoami"]
    assert names.("task-1") == ["bree_help", "whoami"]

    %{"result" => %{"tools" => tools}} =
      conn |> rpc(ctx, "task-1", "tools/list") |> json_response(200)

    assert %{"description" => _, "inputSchema" => %{"type" => "object"}} =
             Enum.find(tools, &(&1["name"] == "whoami"))
  end

  test "initialize tells the harness what the tools cover and to ask bree_help",
       %{conn: conn} = ctx do
    %{"result" => %{"instructions" => text}} =
      conn
      |> rpc(ctx, "front-1", "initialize", %{protocolVersion: "2025-06-18"})
      |> json_response(200)

    assert text =~ "bree_help"
    assert text =~ "asking what Bree can do"
    assert String.length(text) < 2048
  end

  test "tools/list marks the tools a harness should load upfront", %{conn: conn} = ctx do
    %{"result" => %{"tools" => tools}} =
      conn |> rpc(ctx, "front-1", "tools/list") |> json_response(200)

    upfront = for t <- tools, t["_meta"]["anthropic/alwaysLoad"] == true, do: t["name"]
    assert Enum.sort(upfront) == ["bree_help", "whoami"]
    refute Map.has_key?(Enum.find(tools, &(&1["name"] == "front_only")), "_meta")
  end

  describe "skills" do
    test "initialize declares resources and the skills extension", %{conn: conn} = ctx do
      %{"result" => %{"capabilities" => caps}} =
        conn
        |> rpc(ctx, "task-1", "initialize", %{protocolVersion: "2025-06-18"})
        |> json_response(200)

      assert %{"resources" => %{}, "extensions" => %{"io.modelcontextprotocol/skills" => %{}}} =
               caps
    end

    test "skills/list gives each procedure with a manifest that matches what resources/read serves",
         %{conn: conn} = ctx do
      %{
        "result" => %{
          "skills" => skills,
          "resultType" => "complete",
          "ttlMs" => _,
          "cacheScope" => _
        }
      } =
        conn |> rpc(ctx, "task-1", "skills/list") |> json_response(200)

      names = Enum.map(skills, & &1["frontmatter"]["name"])
      assert ["change-environment", "request-network-access", "write-an-extension"] -- names == []

      skill = Enum.find(skills, &(&1["frontmatter"]["name"] == "write-an-extension"))
      assert skill["uri"] == "skill://write-an-extension/SKILL.md"
      assert skill["frontmatter"]["description"] =~ "extension"

      uris = Enum.map(skill["resources"], & &1["uri"])
      assert "skill://write-an-extension/references/guide.md" in uris

      for %{"uri" => uri, "digest" => "sha256:" <> digest, "size" => size} <- skill["resources"] do
        %{
          "result" => %{
            "contents" => [%{"uri" => ^uri, "mimeType" => "text/markdown", "text" => text}]
          }
        } =
          conn |> rpc(ctx, "task-1", "resources/read", %{uri: uri}) |> json_response(200)

        assert byte_size(text) == size
        assert Base.encode16(:crypto.hash(:sha256, text), case: :lower) == digest
      end

      %{"result" => %{"skill" => ^skill}} =
        conn |> rpc(ctx, "task-1", "skills/get", %{uri: skill["uri"]}) |> json_response(200)

      %{"result" => %{"resources" => listed}} =
        conn |> rpc(ctx, "task-1", "resources/list") |> json_response(200)

      assert "skill://write-an-extension/references/guide.md" in Enum.map(listed, & &1["uri"])
    end

    test "an unknown skill or file is invalid params", %{conn: conn} = ctx do
      for {method, uri} <- [
            {"skills/get", "skill://nope/SKILL.md"},
            {"skills/get", "skill://write-an-extension/references/guide.md"},
            {"resources/read", "skill://write-an-extension/../../etc/passwd"},
            {"resources/read", "file:///etc/passwd"}
          ] do
        assert %{"error" => %{"code" => -32602}} =
                 conn |> rpc(ctx, "task-1", method, %{uri: uri}) |> json_response(200)
      end
    end
  end

  test "bree_help answers from the catalog, marked for the caller", %{conn: conn} = ctx do
    ask = fn sandbox, question ->
      %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} =
        conn
        |> rpc(ctx, sandbox, "tools/call", %{name: "bree_help", arguments: %{question: question}})
        |> json_response(200)

      Jason.decode!(text)
    end

    assert %{"entries" => [%{"id" => "whoami", "status" => "available"} | _]} =
             ask.("task-1", "whoami")

    assert %{
             "entries" => [
               %{"id" => "front_only", "status" => "other_agent", "agents" => ["front"]} | _
             ]
           } =
             ask.("task-1", "front_only")

    assert %{"entries" => [], "index" => %{"help" => _}} = ask.("front-1", "xyzzy plugh")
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

      assert %{
               "tool" => "whoami",
               "outcome" => "ok",
               "policy" => "allow",
               "arguments" => %{},
               "result_bytes" => _,
               "duration_ms" => _
             } = data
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
