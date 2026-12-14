defmodule BreeWeb.MCPPolicyApiTest do
  use BreeWeb.ConnCase, async: false

  @moduletag :capture_log

  alias Bree.{Repo, TestMCPServer}

  setup do
    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {ada_user, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    {bob_user, _bob} = Bree.Fixtures.member!(org, "bob")
    Repo.put_org(org.id)
    Bree.Fixtures.github!(org, ada)

    api = fn user, scopes ->
      build_conn()
      |> put_req_header("authorization", "Bearer " <> Bree.Fixtures.token!(user, scopes))
      |> put_req_header("bree-org", "acme")
    end

    %{
      org: org,
      ada: api.(ada_user, ~w(read write setup)),
      ada_write: api.(ada_user, ~w(read write)),
      bob: api.(bob_user, ~w(read write setup)),
      mcp: start_supervised!({TestMCPServer, []})
    }
  end

  test "MCP servers: registered, shown, changed, refreshed and removed by owners", ctx do
    url = TestMCPServer.mcp_url(ctx.mcp)

    assert %{"error" => "insufficient_scope"} =
             ctx.ada_write
             |> post("/api/v0/mcp-servers", %{name: "ext", url: url})
             |> json_response(403)

    assert %{"error" => "forbidden"} =
             ctx.bob
             |> post("/api/v0/mcp-servers", %{name: "ext", url: url})
             |> json_response(403)

    assert %{"server" => s} =
             ctx.ada
             |> post("/api/v0/mcp-servers", %{name: "ext", url: url, kinds: ["task"]})
             |> json_response(201)

    assert %{
             "name" => "ext",
             "auth" => "none",
             "kinds" => ["task"],
             "protocol_version" => "2026-07-28"
           } = s

    assert "ext__echo" in Enum.map(s["tools"], & &1["name"])
    assert s["link_url"] == nil

    assert %{"servers" => [%{"name" => "ext"}]} =
             ctx.bob |> get("/api/v0/mcp-servers") |> json_response(200)

    assert %{"server" => %{"name" => "ext"}} =
             ctx.bob |> get("/api/v0/mcp-servers/ext") |> json_response(200)

    assert ctx.bob |> get("/api/v0/mcp-servers/nope") |> json_response(404)

    assert %{"server" => %{"kinds" => ["front"]}} =
             ctx.ada
             |> patch("/api/v0/mcp-servers/ext", %{kinds: ["front"]})
             |> json_response(200)

    assert %{"error" => "invalid"} =
             ctx.ada |> patch("/api/v0/mcp-servers/ext", %{kinds: []}) |> json_response(422)

    assert %{"server" => %{"tools" => [_ | _]}} =
             ctx.ada |> post("/api/v0/mcp-servers/ext/refresh") |> json_response(200)

    TestMCPServer.put(ctx.mcp, :auth, {:bearer, "x"})

    assert %{"error" => "unreachable"} =
             ctx.ada |> post("/api/v0/mcp-servers/ext/refresh") |> json_response(502)

    assert %{"error" => "invalid"} =
             ctx.bob |> get("/api/v0/mcp-servers/ext/authorization") |> json_response(422)

    assert %{"result" => "removed"} =
             ctx.ada |> delete("/api/v0/mcp-servers/ext") |> json_response(200)
  end

  test "a server that acts as each person gives each person a link", ctx do
    TestMCPServer.put(ctx.mcp, :auth, :oauth)
    url = TestMCPServer.mcp_url(ctx.mcp)

    assert %{
             "server" => %{
               "auth" => "person",
               "linked" => false,
               "link_url" => link,
               "oauth" => oauth
             }
           } =
             ctx.ada
             |> post("/api/v0/mcp-servers", %{name: "ext", url: url, auth: "person"})
             |> json_response(201)

    assert link =~ "/mcp-servers/link/acme/ext"
    assert oauth["registered"]

    assert %{"authorization" => %{"linked" => false, "link_url" => ^link}} =
             ctx.bob |> get("/api/v0/mcp-servers/ext/authorization") |> json_response(200)

    assert %{"authorization" => %{"linked" => false}} =
             ctx.bob |> delete("/api/v0/mcp-servers/ext/authorization") |> json_response(200)
  end

  test "the tool policy: shown to members, changed by owners, and checked", ctx do
    ctx.ada
    |> post("/api/v0/mcp-servers", %{name: "ext", url: TestMCPServer.mcp_url(ctx.mcp)})
    |> json_response(201)

    assert %{
             "policy" => %{
               "settings" => %{"mode" => "all"},
               "servers" => [%{"name" => "ext", "mode" => "inherit"}],
               "tools" => tools
             }
           } =
             ctx.bob |> get("/api/v0/tool-policy") |> json_response(200)

    assert %{"name" => "ext__echo", "source" => "ext"} in tools

    assert %{"error" => "forbidden"} =
             ctx.bob |> patch("/api/v0/tool-policy", %{mode: "none"}) |> json_response(403)

    assert %{"policy" => %{"settings" => %{"mode" => "listed", "allowed" => ["whoami"]}}} =
             ctx.ada
             |> patch("/api/v0/tool-policy", %{mode: "listed", allowed: ["whoami"]})
             |> json_response(200)

    assert %{"policy" => %{"servers" => [%{"mode" => "all"}]}} =
             ctx.ada
             |> patch("/api/v0/tool-policy/servers/ext", %{mode: "all"})
             |> json_response(200)

    assert %{"rule" => %{"id" => id, "specificity" => [1, 1], "outcome" => "ask"}} =
             ctx.ada
             |> post("/api/v0/tool-policy/rules", %{
               tool: "ext__*",
               outcome: "ask",
               kinds: ["task"],
               timeout_seconds: 60
             })
             |> json_response(201)

    assert %{"error" => "invalid"} =
             ctx.ada
             |> post("/api/v0/tool-policy/rules", %{tool: "x", outcome: "nope"})
             |> json_response(422)

    assert %{
             "decision" => %{
               "outcome" => "ask",
               "timeout_seconds" => 60,
               "approvers" => "person",
               "rule" => %{"id" => ^id}
             }
           } =
             ctx.bob
             |> post("/api/v0/tool-policy/check", %{tool: "ext__echo", kind: "task"})
             |> json_response(200)

    assert %{
             "decision" => %{
               "outcome" => "allow",
               "why" => "the ext server's switch allows every tool"
             }
           } =
             ctx.bob
             |> post("/api/v0/tool-policy/check", %{tool: "ext__echo", kind: "front"})
             |> json_response(200)

    assert %{"decision" => %{"outcome" => "deny"}} =
             ctx.bob
             |> post("/api/v0/tool-policy/check", %{tool: "start_task", kind: "front"})
             |> json_response(200)

    assert %{"result" => "removed"} =
             ctx.ada |> delete("/api/v0/tool-policy/rules/#{id}") |> json_response(200)

    assert ctx.ada |> delete("/api/v0/tool-policy/rules/#{id}") |> json_response(404)
  end
end
