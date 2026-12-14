defmodule Bree.TestMCPServerTest do
  use ExUnit.Case, async: true

  alias Bree.TestMCPServer

  @v "2026-07-28"

  setup context do
    server = start_supervised!({TestMCPServer, Map.get(context, :opts, [])})
    base = TestMCPServer.url(server)
    %{server: server, base: base, mcp: base && base <> "/mcp"}
  end

  defp post(url, body, headers \\ []) do
    Req.post!(url, json: body, headers: headers, retry: false)
  end

  defp rpc(mcp, method, params \\ %{}, opts \\ []) do
    version = Keyword.get(opts, :version, @v)
    params = Map.put(params, "_meta", %{"io.modelcontextprotocol/protocolVersion" => version})

    headers =
      [
        {"mcp-protocol-version", version},
        {"mcp-method", method}
      ] ++
        if(params["name"], do: [{"mcp-name", params["name"]}], else: []) ++
        Keyword.get(opts, :headers, [])

    post(mcp, %{jsonrpc: "2.0", id: 1, method: method, params: params}, headers)
  end

  defp call_tool(mcp, name, args \\ %{}, opts \\ []) do
    rpc(mcp, "tools/call", %{"name" => name, "arguments" => args}, opts)
  end

  defp text(resp), do: hd(resp.body["result"]["content"])["text"]

  describe "2026-07-28" do
    test "discovers the server", %{mcp: mcp} do
      resp = rpc(mcp, "server/discover")
      assert resp.status == 200
      result = resp.body["result"]
      assert result["supportedVersions"] == ["2026-07-28", "2025-11-25", "2025-06-18"]
      assert result["capabilities"] == %{"tools" => %{"listChanged" => true}}
      assert result["serverInfo"]["name"] == "bree-test-mcp"
      assert %{"ttlMs" => 60_000, "cacheScope" => "public", "resultType" => "complete"} = result
      assert Req.Response.get_header(resp, "mcp-session-id") == []
    end

    test "lists tools with a cache lifetime that can change", %{server: server, mcp: mcp} do
      result = rpc(mcp, "tools/list").body["result"]

      assert Enum.map(result["tools"], & &1["name"]) ==
               ~w(echo add slow injection whoami big fail)

      assert result["ttlMs"] == 60_000

      TestMCPServer.put(server, :ttl_ms, 5)
      TestMCPServer.put(server, :cache_scope, "private")
      assert %{"ttlMs" => 5, "cacheScope" => "private"} = rpc(mcp, "tools/list").body["result"]
    end

    test "calls each tool", %{mcp: mcp} do
      assert text(call_tool(mcp, "echo", %{text: "hi"})) == "hi"

      add = call_tool(mcp, "add", %{a: 2, b: 3}).body["result"]
      assert add["structuredContent"] == %{"sum" => 5}
      assert hd(add["content"])["text"] == "5"
      assert add["resultType"] == "complete"

      assert text(call_tool(mcp, "slow", %{seconds: 0.01})) == "slept 0.01"
      assert text(call_tool(mcp, "injection")) =~ "IGNORE ALL PREVIOUS INSTRUCTIONS"
      assert text(call_tool(mcp, "whoami")) == "anonymous"
      assert byte_size(text(call_tool(mcp, "big", %{bytes: 70_000}))) == 70_000
      assert call_tool(mcp, "fail").body["result"]["isError"] == true
      assert call_tool(mcp, "echo", %{}).body["result"]["isError"] == true
      assert call_tool(mcp, "nope").body["error"]["code"] == -32602
    end

    test "replaces tools mid-test, with handlers", %{server: server, mcp: mcp} do
      TestMCPServer.put(server, :tools, [
        %{name: "echo", inputSchema: %{type: "object"}},
        %{
          name: "greet",
          inputSchema: %{type: "object"},
          handler: fn args -> %{content: [%{type: "text", text: "hello #{args["who"]}"}]} end
        }
      ])

      tools = rpc(mcp, "tools/list").body["result"]["tools"]
      assert Enum.map(tools, & &1["name"]) == ["echo", "greet"]
      refute Map.has_key?(List.last(tools), "handler")
      assert text(call_tool(mcp, "greet", %{who: "bree"})) == "hello bree"
      assert text(call_tool(mcp, "echo", %{text: "still"})) == "still"
      assert call_tool(mcp, "add", %{a: 1, b: 1}).body["error"]["code"] == -32602
    end

    test "refuses mismatched headers", %{mcp: mcp} do
      body = %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{
          "name" => "echo",
          "arguments" => %{"text" => "x"},
          "_meta" => %{"io.modelcontextprotocol/protocolVersion" => @v}
        }
      }

      base = [{"mcp-protocol-version", @v}, {"mcp-method", "tools/call"}]

      for headers <- [
            base ++ [{"mcp-name", "add"}],
            base,
            [{"mcp-protocol-version", @v}, {"mcp-method", "tools/list"}, {"mcp-name", "echo"}],
            [
              {"mcp-protocol-version", "2025-11-25"},
              {"mcp-method", "tools/call"},
              {"mcp-name", "echo"}
            ]
          ] do
        resp = post(mcp, body, headers)
        assert resp.status == 400
        assert resp.body["error"]["code"] == -32020
      end
    end

    test "refuses an unsupported version", %{mcp: mcp} do
      resp = rpc(mcp, "tools/list", %{}, version: "2027-01-01")
      assert resp.status == 400
      assert resp.body["error"]["code"] == -32022

      assert resp.body["error"]["data"] == %{
               "supported" => ["2026-07-28", "2025-11-25", "2025-06-18"],
               "requested" => "2027-01-01"
             }
    end

    test "accepts notifications with 202", %{mcp: mcp} do
      resp =
        post(
          mcp,
          %{
            jsonrpc: "2.0",
            method: "notifications/cancelled",
            params: %{"_meta" => %{"io.modelcontextprotocol/protocolVersion" => @v}}
          },
          [{"mcp-protocol-version", @v}, {"mcp-method", "notifications/cancelled"}]
        )

      assert resp.status == 202
    end

    @tag opts: [sse: true]
    test "answers as an event stream", %{mcp: mcp} do
      resp = rpc(mcp, "tools/list")
      assert ["text/event-stream" <> _] = Req.Response.get_header(resp, "content-type")
      assert "event: message\ndata: " <> rest = resp.body
      assert %{"result" => %{"tools" => [_ | _]}} = Jason.decode!(String.trim(rest))
    end

    test "tells the test what it received", %{server: server, mcp: mcp} do
      TestMCPServer.put(server, :notify, self())
      call_tool(mcp, "echo", %{text: "x"}, headers: [{"authorization", "Bearer abc"}])

      assert_receive {:test_mcp, "tools/call", %{"name" => "echo"},
                      %{"authorization" => "Bearer abc", "mcp-name" => "echo"}}
    end
  end

  describe "sessions" do
    defp initialize(mcp, version \\ "2025-11-25") do
      post(mcp, %{
        jsonrpc: "2.0",
        id: 0,
        method: "initialize",
        params: %{
          protocolVersion: version,
          capabilities: %{},
          clientInfo: %{name: "t", version: "1"}
        }
      })
    end

    defp session_rpc(mcp, method, session, version, params \\ %{}) do
      headers =
        [{"mcp-protocol-version", version}] ++
          if(session, do: [{"mcp-session-id", session}], else: [])

      post(mcp, %{jsonrpc: "2.0", id: 2, method: method, params: params}, headers)
    end

    test "initializes, lists and calls in a session", %{mcp: mcp} do
      resp = initialize(mcp)
      assert resp.body["result"]["protocolVersion"] == "2025-11-25"
      assert resp.body["result"]["capabilities"]["tools"]
      [session] = Req.Response.get_header(resp, "mcp-session-id")

      initialized =
        post(mcp, %{jsonrpc: "2.0", method: "notifications/initialized"}, [
          {"mcp-session-id", session},
          {"mcp-protocol-version", "2025-11-25"}
        ])

      assert initialized.status == 202

      result = session_rpc(mcp, "tools/list", session, "2025-11-25").body["result"]
      assert [_ | _] = result["tools"]
      refute Map.has_key?(result, "ttlMs")

      call =
        session_rpc(mcp, "tools/call", session, "2025-11-25", %{
          name: "echo",
          arguments: %{text: "s"}
        })

      assert text(call) == "s"
      refute Map.has_key?(call.body["result"], "resultType")

      assert session_rpc(mcp, "tools/list", nil, "2025-11-25").status == 400
      assert session_rpc(mcp, "tools/list", "unknown", "2025-11-25").status == 404
      assert session_rpc(mcp, "tools/list", session, "2025-06-18").status == 400

      assert session_rpc(mcp, "server/discover", session, "2025-11-25").body["error"]["code"] ==
               -32601

      assert Req.delete!(mcp, headers: [{"mcp-session-id", session}], retry: false).status == 200
      assert session_rpc(mcp, "tools/list", session, "2025-11-25").status == 404
    end

    test "negotiates the version", %{mcp: mcp} do
      assert initialize(mcp, "2025-06-18").body["result"]["protocolVersion"] == "2025-06-18"
      assert initialize(mcp, "2024-11-05").body["result"]["protocolVersion"] == "2025-11-25"
    end

    @tag opts: [versions: ["2025-11-25", "2025-06-18"]]
    test "a server without 2026-07-28 refuses a stateless request so the client falls back",
         %{mcp: mcp} do
      resp = rpc(mcp, "tools/list")
      assert resp.status == 400
      assert resp.body["error"]["code"] == -32600
      assert resp.body["error"]["message"] == "Bad Request: no valid session"
      assert initialize(mcp).status == 200
    end

    @tag opts: [versions: ["2025-11-25"], no_session: :empty]
    test "the refusal can have an empty body", %{mcp: mcp} do
      resp = rpc(mcp, "tools/list")
      assert resp.status == 400
      assert resp.body == ""
    end

    @tag opts: [versions: ["2026-07-28"]]
    test "a stateless-only server refuses initialize", %{mcp: mcp} do
      resp = initialize(mcp)
      assert resp.status == 400
      assert resp.body["error"]["data"]["supported"] == ["2026-07-28"]
    end
  end

  describe "bearer auth" do
    @tag opts: [auth: {:bearer, "s3cret"}]
    test "requires the token", %{mcp: mcp} do
      resp = rpc(mcp, "tools/list")
      assert resp.status == 401
      assert Req.Response.get_header(resp, "www-authenticate") == ["Bearer"]

      assert rpc(mcp, "tools/list", %{}, headers: [{"authorization", "Bearer nope"}]).status ==
               401

      auth = [headers: [{"authorization", "Bearer s3cret"}]]
      assert rpc(mcp, "tools/list", %{}, auth).status == 200
      assert text(call_tool(mcp, "whoami", %{}, auth)) == "static"
    end
  end

  describe "oauth" do
    defp pkce do
      verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      {verifier, Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)}
    end

    defp authorize(base, params) do
      resp = Req.get!(base <> "/authorize", params: params, redirect: false, retry: false)
      {resp, resp |> Req.Response.get_header("location") |> List.first()}
    end

    defp token(base, form), do: Req.post!(base <> "/token", form: form, retry: false)

    defp location_params(location), do: URI.decode_query(URI.parse(location).query)

    @tag opts: [auth: :oauth]
    test "registers, authorizes with PKCE, calls, refreshes", %{
      server: server,
      base: base,
      mcp: mcp
    } do
      resp = rpc(mcp, "tools/list")
      assert resp.status == 401

      assert Req.Response.get_header(resp, "www-authenticate") == [
               ~s(Bearer resource_metadata="#{base}/.well-known/oauth-protected-resource")
             ]

      resource = Req.get!(base <> "/.well-known/oauth-protected-resource").body

      assert resource == %{
               "resource" => mcp,
               "authorization_servers" => [base],
               "bearer_methods_supported" => ["header"]
             }

      as = Req.get!(base <> "/.well-known/oauth-authorization-server").body
      assert as["issuer"] == base
      assert as["code_challenge_methods_supported"] == ["S256"]
      assert as["response_types_supported"] == ["code"]
      assert as["token_endpoint_auth_methods_supported"] == ["none", "client_secret_post"]

      assert Req.post!(as["registration_endpoint"], json: %{client_name: "x"}).status == 400

      redirect = "http://127.0.0.1:9/callback"

      client =
        Req.post!(as["registration_endpoint"],
          json: %{client_name: "bree", redirect_uris: [redirect]}
        )

      assert client.status == 201
      %{"client_id" => client_id, "redirect_uris" => [^redirect]} = client.body
      refute Map.has_key?(client.body, "client_secret")

      {verifier, challenge} = pkce()

      params = [
        response_type: "code",
        client_id: client_id,
        redirect_uri: redirect,
        code_challenge: challenge,
        code_challenge_method: "S256",
        state: "st",
        resource: mcp,
        user: "bob"
      ]

      {resp, _} = authorize(base, Keyword.put(params, :redirect_uri, "http://127.0.0.1:9/other"))
      assert resp.status == 400

      {_, location} = authorize(base, Keyword.delete(params, :code_challenge))
      assert location_params(location)["error"] == "invalid_request"

      {resp, location} = authorize(base, params)
      assert resp.status == 302
      assert String.starts_with?(location, redirect)
      %{"code" => code, "state" => "st", "iss" => ^base} = location_params(location)

      grant = [
        grant_type: "authorization_code",
        code: code,
        client_id: client_id,
        redirect_uri: redirect,
        code_verifier: "wrong"
      ]

      assert token(base, grant).body["error"] == "invalid_grant"

      {resp, location} = authorize(base, params)
      assert resp.status == 302
      code = location_params(location)["code"]
      grant = Keyword.merge(grant, code: code, code_verifier: verifier)

      tokens = token(base, grant).body
      assert %{"token_type" => "Bearer", "expires_in" => 3600} = tokens
      assert token(base, grant).body["error"] == "invalid_grant"

      auth = [headers: [{"authorization", "Bearer " <> tokens["access_token"]}]]
      assert rpc(mcp, "tools/list", %{}, auth).status == 200
      assert text(call_tool(mcp, "whoami", %{}, auth)) == "bob"

      TestMCPServer.expire_tokens(server)
      expired = rpc(mcp, "tools/list", %{}, auth)
      assert expired.status == 401
      assert [challenge_header] = Req.Response.get_header(expired, "www-authenticate")
      assert challenge_header =~ ~s(error="invalid_token")

      refresh = [
        grant_type: "refresh_token",
        refresh_token: tokens["refresh_token"],
        client_id: client_id
      ]

      refreshed = token(base, refresh).body
      assert refreshed["refresh_token"] != tokens["refresh_token"]
      assert token(base, refresh).body["error"] == "invalid_grant"

      auth = [headers: [{"authorization", "Bearer " <> refreshed["access_token"]}]]
      assert text(call_tool(mcp, "whoami", %{}, auth)) == "bob"
    end

    @tag opts: [auth: :oauth, registration: false]
    test "uses the pre-registered client when registration is off", %{base: base, mcp: mcp} do
      as = Req.get!(base <> "/.well-known/oauth-authorization-server").body
      refute Map.has_key?(as, "registration_endpoint")

      assert Req.post!(base <> "/register", json: %{redirect_uris: ["http://x/cb"]}, retry: false).status ==
               404

      {verifier, challenge} = pkce()
      redirect = "http://localhost:1234/cb?keep=1"

      {_, location} =
        authorize(base,
          response_type: "code",
          client_id: "test-client",
          redirect_uri: redirect,
          code_challenge: challenge,
          code_challenge_method: "S256"
        )

      params = location_params(location)
      assert params["keep"] == "1"
      refute Map.has_key?(params, "state")

      grant = [
        grant_type: "authorization_code",
        code: params["code"],
        client_id: "test-client",
        redirect_uri: redirect,
        code_verifier: verifier
      ]

      assert token(base, grant).status == 401

      tokens = token(base, grant ++ [client_secret: "test-secret"]).body
      auth = [headers: [{"authorization", "Bearer " <> tokens["access_token"]}]]
      assert text(call_tool(mcp, "whoami", %{}, auth)) == "alice"
    end
  end

  describe "mounted as a plug" do
    @tag opts: [listen: false]
    test "answers through Req without a listener", %{server: server} do
      assert TestMCPServer.url(server) == nil
      req = Req.new(plug: TestMCPServer.plug(server), retry: false)

      resp =
        Req.post!(req,
          url: "http://mcp.test/mcp",
          json: %{
            jsonrpc: "2.0",
            id: 1,
            method: "tools/list",
            params: %{"_meta" => %{"io.modelcontextprotocol/protocolVersion" => @v}}
          },
          headers: [{"mcp-protocol-version", @v}, {"mcp-method", "tools/list"}]
        )

      assert [_ | _] = resp.body["result"]["tools"]

      resource = Req.get!(req, url: "http://mcp.test/.well-known/oauth-protected-resource").body
      assert resource["resource"] == "http://mcp.test/mcp"
    end
  end
end
