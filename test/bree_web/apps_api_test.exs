defmodule BreeWeb.AppsApiTest do
  use BreeWeb.ConnCase, async: false

  @moduletag :capture_log

  import Ecto.Query
  alias Bree.{Agents, Apps, Fixtures, Repo, TestApp, Tools}
  alias Bree.Apps.{Merge, Tokens}
  alias Bree.Accounts.Principal
  alias Bree.Agents.Agent
  alias Bree.Auth.Secret
  alias Bree.People.{Identity, User}
  alias Bree.Tools.Context

  setup {Mox, :set_mox_global}

  setup do
    TestApp.quiet_agents()
    Mox.stub(Bree.TokenReviewMock, :review, fn _, _ -> {:error, :unauthenticated} end)
    on_exit(&TestApp.stop_agents/0)
    previous = Application.get_env(:bree, :public_url)
    on_exit(fn -> Application.put_env(:bree, :public_url, previous) end)
    Application.put_env(:bree, :public_url, TestApp.audience())

    org = TestApp.org!()
    key = TestApp.key()
    app = TestApp.register!(org.owner, key)
    Map.merge(org, %{key: key, app: app})
  end

  defp system(fun), do: Repo.system(fun)

  defp app_conn(token),
    do: build_conn() |> put_req_header("authorization", "Bearer " <> token)

  defp user_conn(user, org, scopes \\ ~w(read write setup)) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> Fixtures.token!(user, scopes))
    |> put_req_header("bree-org", org.slug)
  end

  defp browser(user), do: build_conn() |> init_test_session(%{user_id: user.id})

  defp token!(app, org, key, overrides \\ %{}) do
    {:ok, %{access_token: token}} = TestApp.exchange(app, org, key, overrides)
    token
  end

  defp auth!(token) do
    {:ok, auth} = Tokens.authenticate(token)
    auth
  end

  defp exchange_params(assertion),
    do: %{
      "grant_type" => "urn:ietf:params:oauth:grant-type:token-exchange",
      "subject_token" => assertion,
      "subject_token_type" => "urn:ietf:params:oauth:token-type:jwt"
    }

  describe "the token exchange" do
    test "answers as RFC 8693 does, with no session", c do
      assertion = TestApp.assertion(c.app, c.org, c.key)

      body =
        build_conn()
        |> post("/api/v0/apps/token", exchange_params(assertion))
        |> json_response(200)

      assert %{
               "access_token" => "bree_app_" <> _,
               "issued_token_type" => "urn:ietf:params:oauth:token-type:access_token",
               "token_type" => "Bearer",
               "expires_in" => n,
               "conversation_id" => _
             } = body

      assert n <= 900
    end

    test "errors are in RFC 6749's form", c do
      conn = post(build_conn(), "/api/v0/apps/token", exchange_params("nonsense"))
      assert %{"error" => "invalid_grant", "error_description" => _} = json_response(conn, 400)
      assert get_resp_header(conn, "cache-control") == ["no-store"]

      assert %{"error" => "unsupported_grant_type"} =
               build_conn()
               |> post("/api/v0/apps/token", %{"grant_type" => "password"})
               |> json_response(400)

      Application.put_env(:bree, :public_url, nil)
      assertion = TestApp.assertion(c.app, c.org, c.key)

      assert %{"error" => "invalid_request"} =
               build_conn()
               |> post("/api/v0/apps/token", exchange_params(assertion))
               |> json_response(400)
    end

    test "neither the assertion, the credential nor the token reaches a log", c do
      level = Logger.level()
      on_exit(fn -> Logger.configure(level: level) end)
      Logger.configure(level: :debug)

      assertion =
        TestApp.assertion(c.app, c.org, c.key, %{
          "credential" => %{
            "access_token" => "canary-credential",
            "expires_at" => System.system_time(:second) + 600
          }
        })

      {token, log} =
        ExUnit.CaptureLog.with_log(fn ->
          body =
            build_conn()
            |> post("/api/v0/apps/token", exchange_params(assertion))
            |> json_response(200)

          post(build_conn(), "/api/v0/apps/token", exchange_params(assertion))
          get(app_conn(body["access_token"]), "/api/v0/app/conversation")
          body["access_token"]
        end)

      assert log =~ "app assertion refused"
      assert log =~ "[FILTERED]"
      refute log =~ "canary-credential"
      refute log =~ assertion
      refute log =~ token

      audit = system(fn -> Repo.all(Bree.Audit.Event) end)
      refute inspect(audit, limit: :infinity, printable_limit: :infinity) =~ "canary"
    end
  end

  describe "which routes a token opens" do
    defp path(route),
      do: String.replace(route.path, ~r/[:*]\w+/, Ecto.UUID.generate())

    defp routes(app?) do
      for r <- Phoenix.Router.routes(BreeWeb.Router),
          String.starts_with?(r.path, "/api/v0/app/") == app?,
          do: r
    end

    test "an app token gets 401 on every other API route", c do
      token = token!(c.app, c.org, c.key)

      open =
        ~w(/api/v0/auth/device /api/v0/auth/token /api/v0/auth/revoke /api/v0/apps/token)

      checked =
        for r <- routes(false),
            r.path == "/mcp" or String.starts_with?(r.path, ["/api/", "/internal/", "/ext/"]),
            r.path not in open,
            not (r.path == "/mcp" and r.verb != :post) do
          conn =
            app_conn(token)
            |> put_req_header("bree-org", c.org.slug)
            |> dispatch(@endpoint, r.verb, path(r), %{})

          assert conn.status == 401, "#{r.verb} #{r.path} answered #{conn.status}"
        end

      assert length(checked) > 100
    end

    test "a user's token gets 401 on every app route", c do
      token = Fixtures.token!(c.user)
      assert length(routes(true)) == 4

      for r <- routes(true) do
        conn = dispatch(app_conn(token), @endpoint, r.verb, path(r), %{})
        assert conn.status == 401, "#{r.verb} #{r.path} answered #{conn.status}"
      end
    end

    test "a token reaches only its own conversation", c do
      mine = token!(c.app, c.org, c.key)

      others =
        for overrides <- [
              %{"resource" => %{"id" => "record-2", "audience" => "staff"}},
              %{"resource" => %{"id" => "record-1", "audience" => "customer"}}
            ],
            do: auth!(token!(c.app, c.org, c.key, overrides)).token.conversation_id

      mine_id = auth!(mine).token.conversation_id
      assert length(Enum.uniq([mine_id | others])) == 3

      assert %{"message" => %{"conversation_id" => ^mine_id, "source" => "human"}} =
               app_conn(mine)
               |> post("/api/v0/app/conversation/messages", %{
                 "body" => "hello",
                 "conversation_id" => hd(others)
               })
               |> json_response(202)

      assert %{"id" => ^mine_id, "resource" => %{"id" => "record-1", "audience" => "staff"}} =
               app_conn(mine) |> get("/api/v0/app/conversation") |> json_response(200)

      for id <- [mine_id | others] do
        conn = user_conn(c.user, c.org)
        assert conn |> get("/api/v0/conversations/#{id}") |> response(404)
      end

      assert %{"conversations" => []} =
               user_conn(c.user, c.org)
               |> get("/api/v0/conversations")
               |> json_response(200)

      assert browser(c.user) |> get("/conversations/#{mine_id}") |> response(404)
    end

    test "the same resource is the same conversation, for another person too", c do
      a = auth!(token!(c.app, c.org, c.key))
      b = auth!(token!(c.app, c.org, c.key, %{"sub" => "u2", "name" => "Alan"}))
      assert a.token.conversation_id == b.token.conversation_id
      assert a.principal.id != b.principal.id
    end

    test "an event stream ends when access is turned off", c do
      token = token!(c.app, c.org, c.key)
      test = self()

      stream =
        Task.async(fn ->
          send(test, :streaming)
          get(app_conn(token), "/api/v0/app/conversation/events?wait=30")
        end)

      assert_receive :streaming
      {:ok, _} = Apps.disable(c.owner, c.app.name)
      assert %{status: 200} = Task.await(stream, 5_000)

      assert app_conn(token) |> get("/api/v0/app/conversation/events") |> response(401)
    end

    test "an event stream ends when the token expires", c do
      soon = System.system_time(:second) + 2

      token =
        token!(c.app, c.org, c.key, %{
          "credential" => %{"access_token" => "c", "expires_at" => soon}
        })

      stream =
        Task.async(fn -> get(app_conn(token), "/api/v0/app/conversation/events?wait=30") end)

      assert %{status: 200} = Task.await(stream, 5_000)
    end

    test "an app's conversation offers its agent no tools", c do
      %{org: org, token: %{conversation_id: id}, principal: principal} =
        auth!(token!(c.app, c.org, c.key))

      Repo.with_org(org.id, fn ->
        agent = Repo.get_by!(Agent, conversation_id: id, kind: "front")
        ctx = %Context{agent: agent, org: org, principal: principal}

        assert [] == Tools.list(ctx)
        assert [] == Tools.offered(ctx)
        assert {:error, :unknown_tool} = Tools.call(ctx, "bree_help", %{"question" => "?"})
        refute BreeWeb.MCP.instructions(ctx) =~ c.app.name
      end)
    end
  end

  describe "a roleless principal" do
    setup c do
      auth = auth!(token!(c.app, c.org, c.key))
      user = system(fn -> Repo.get!(User, auth.principal.user_id) end)
      %{auth: auth, person: user}
    end

    test "isn't a member anywhere", c do
      assert c.auth.principal.role == nil
      assert c.auth.principal.kind == "human"

      assert {:error, :not_a_member} = Bree.Organizations.scope_for(c.person, c.org.slug)
      assert Bree.Organizations.membership(c.person, c.org) == nil
      assert Bree.Organizations.memberships(c.person) == []

      Repo.with_org(c.org.id, fn ->
        ids = Enum.map(Bree.Organizations.members(c.owner), & &1.id)
        refute c.auth.principal.id in ids

        refute Bree.Extensions.Actions.People.find(c.org.id, %{
                 "handle" => c.auth.principal.handle
               })
      end)

      assert user_conn(c.person, c.org) |> get("/api/v0/org") |> response(404)
      assert browser(c.person) |> get("/activity?org=#{c.org.slug}") |> response(403)
    end

    test "isn't a member to Slack, GitHub or an MCP link", c do
      system(fn ->
        for {provider, subject} <- [{"slack:T1", "U9"}, {"github", "9"}] do
          Repo.insert!(%Identity{user_id: c.person.id, provider: provider, subject: subject})
        end
      end)

      connection = %Bree.Slack.Connection{org_id: c.org.id, team_id: "T1"}
      assert :not_member = Bree.Slack.principal_for(connection, "U9")
      assert :not_member = Bree.GitHub.Intake.principal_for(c.org.id, 9)

      Repo.with_org(c.org.id, fn ->
        refute Bree.Extensions.Actions.People.find(c.org.id, %{"slack_user" => "U9"})
      end)

      assert browser(c.person)
             |> get("/mcp-servers/link/#{c.org.slug}/#{c.app.name}")
             |> response(404)
    end

    test "gets the role on the same principal when invited", c do
      email = "grace@#{c.org.slug}.test"

      system(fn ->
        Repo.insert!(%Bree.People.UserEmail{
          user_id: c.person.id,
          email: email,
          verified_at: DateTime.utc_now()
        })
      end)

      {:ok, invitation, :created, _} =
        Repo.with_org(c.org.id, fn ->
          Bree.Invitations.create(c.owner, %{email: email})
        end)

      {:ok, {_, principal}} = Bree.Invitations.accept(c.person, invitation.id)
      assert principal.id == c.auth.principal.id
      assert principal.role == "member"
    end
  end

  describe "who a person is" do
    test "one user in two organizations has a principal in each", c do
      admin = c.user
      TestApp.instance_admin!(admin)
      other = TestApp.org!()

      app =
        TestApp.register!(c.owner, c.key, %{"instance" => true, "tools" => []})

      for org <- [c, other], do: {:ok, _} = Apps.put_access(org.owner, app.name, %{})

      a = auth!(token!(app, c.org, c.key)).principal
      b = auth!(token!(app, other.org, c.key)).principal

      assert a.user_id == b.user_id
      assert a.org_id != b.org_id
    end

    test "a member who comes in through the app keeps one principal", c do
      link_member(c)
      auth = auth!(token!(c.app, c.org, c.key))
      assert auth.principal.id == c.owner.principal.id
      assert auth.principal.role == "owner"
    end

    test "email links only for a listed domain and a verified email", c do
      email = c.owner.principal.handle <> "@#{c.org.slug}.test"
      domain = "#{c.org.slug}.test"
      vouch = fn sub, extra -> Map.merge(%{"sub" => sub, "email" => email}, extra) end

      user = fn overrides ->
        auth!(token!(c.app, c.org, c.key, overrides)).principal.user_id
      end

      assert user.(vouch.("unlisted", %{"email_verified" => true})) != c.user.id

      TestApp.instance_admin!(c.user)
      {:ok, _} = Apps.update(c.owner, c.app.name, %{"link_email_domains" => [domain]})

      assert user.(vouch.("unverified", %{})) != c.user.id
      assert user.(vouch.("claimed", %{"email_verified" => "true"})) != c.user.id
      assert user.(vouch.("listed", %{"email_verified" => true})) == c.user.id
    end

    test "a person already vouched for is merged once their email links", c do
      email = c.owner.principal.handle <> "@#{c.org.slug}.test"
      vouched = %{"email" => email, "email_verified" => true}
      before = auth!(token!(c.app, c.org, c.key, vouched)).principal

      TestApp.instance_admin!(c.user)

      {:ok, _} =
        Apps.update(c.owner, c.app.name, %{"link_email_domains" => ["#{c.org.slug}.test"]})

      assert auth!(token!(c.app, c.org, c.key, vouched)).principal.id == c.owner.principal.id
      assert system(fn -> Repo.get(User, before.user_id) end) == nil
    end

    test "an email never merges a real account into another", c do
      link_member(c)
      {other, _} = Fixtures.member!(c.org, "bob#{System.unique_integer([:positive])}")
      TestApp.instance_admin!(c.user)

      {:ok, _} =
        Apps.update(c.owner, c.app.name, %{"link_email_domains" => ["#{c.org.slug}.test"]})

      [email] = Bree.People.emails(other)

      auth =
        auth!(token!(c.app, c.org, c.key, %{"email" => email, "email_verified" => true}))

      assert auth.principal.user_id == c.user.id
      assert system(fn -> Repo.get(User, c.user.id) end)
    end

    test "only an instance admin lists domains, and new keys clear the list", c do
      assert {:error, :not_instance_admin} =
               Apps.update(c.owner, c.app.name, %{"link_email_domains" => ["acme.test"]})

      TestApp.instance_admin!(c.user)

      {:ok, app} =
        Apps.update(c.owner, c.app.name, %{"link_email_domains" => ["acme.test"]})

      assert app.link_email_domains == ["acme.test"]

      system(fn -> Repo.delete_all(Bree.People.InstanceAdmin) end)

      assert {:error, :not_instance_admin} =
               Apps.update(c.owner, c.app.name, %{"link_email_domains" => []})

      {:ok, app} = Apps.update(c.owner, c.app.name, %{"jwks" => TestApp.jwks(TestApp.key())})
      assert app.link_email_domains == []
    end
  end

  defp link_member(c) do
    system(fn ->
      Repo.insert!(%Identity{user_id: c.user.id, provider: "app:" <> c.app.name, subject: "u1"})
    end)
  end

  describe "linking" do
    setup c do
      token = token!(c.app, c.org, c.key)

      %{"link_url" => url, "expires_in" => 600} =
        app_conn(token) |> post("/api/v0/app/link") |> json_response(200)

      {signed_in, _} = Fixtures.member!(c.org, "hopper#{System.unique_integer([:positive])}")

      %{
        token: token,
        vouched: auth!(token).principal,
        signed_in: signed_in,
        path: URI.parse(url).path
      }
    end

    test "shows who is being joined, and needs a signed-in person's POST", c do
      html = build_conn() |> get(c.path) |> html_response(200)
      assert html =~ c.app.name
      assert html =~ "Grace"
      refute html =~ "<form"

      html = browser(c.signed_in) |> get(c.path) |> html_response(200)
      assert html =~ c.signed_in.name
      assert html =~ "u1"
      assert system(fn -> Repo.get(User, c.vouched.user_id) end)

      assert build_conn() |> init_test_session(%{}) |> post(c.path <> "/confirm") |> response(302)
      assert system(fn -> Repo.get(User, c.vouched.user_id) end)
    end

    test "merges the app's user into the signed-in one, once", c do
      {:ok, _} = TestApp.exchange(c.app, c.org, c.key)

      assert browser(c.signed_in) |> post(c.path <> "/confirm") |> html_response(200)
      assert system(fn -> Repo.get(User, c.vouched.user_id) end) == nil

      member = Bree.Organizations.membership(c.signed_in, c.org)
      assert auth!(c.token).principal.id == member.id
      assert auth!(token!(c.app, c.org, c.key)).principal.id == member.id

      assert browser(c.signed_in) |> post(c.path <> "/confirm") |> response(404)
      assert browser(c.signed_in) |> get(c.path) |> response(404)
    end

    test "moves the principal itself to someone who had none in the organization", c do
      outsider = TestApp.org!()
      assert browser(outsider.user) |> post(c.path <> "/confirm") |> response(200)
      assert auth!(c.token).principal.id == c.vouched.id
      assert auth!(c.token).principal.user_id == outsider.user.id
    end

    test "an expired link does nothing", c do
      system(fn -> Repo.update_all(Bree.Apps.Link, set: [expires_at: DateTime.utc_now()]) end)
      assert browser(c.signed_in) |> post(c.path <> "/confirm") |> response(404)
      assert system(fn -> Repo.get(User, c.vouched.user_id) end)
    end

    test "an earlier link can't move an account someone has since claimed", c do
      %{"link_url" => second} =
        app_conn(c.token) |> post("/api/v0/app/link") |> json_response(200)

      {thief, _} = Fixtures.member!(c.org, "eve#{System.unique_integer([:positive])}")

      assert browser(c.signed_in) |> post(c.path <> "/confirm") |> response(200)
      assert browser(thief) |> post(URI.parse(second).path <> "/confirm") |> response(409)

      member = Bree.Organizations.membership(c.signed_in, c.org)
      assert auth!(c.token).principal.id == member.id
      assert system(fn -> Repo.get(User, c.signed_in.id) end)
    end

    test "a person joined to a real user isn't offered another link", c do
      assert browser(c.signed_in) |> post(c.path <> "/confirm") |> response(200)

      assert app_conn(c.token) |> post("/api/v0/app/link") |> json_response(409)
    end

    test "moves every foreign key to users and principals" do
      %{rows: rows} =
        system(fn ->
          Repo.query!("""
          SELECT f.relname, c.relname, a.attname
          FROM pg_constraint k
          JOIN pg_class c ON c.oid = k.conrelid
          JOIN pg_class f ON f.oid = k.confrelid
          JOIN LATERAL unnest(k.conkey, k.confkey) AS cols(col, ref) ON true
          JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attnum = cols.col
          JOIN pg_attribute r ON r.attrelid = k.confrelid AND r.attnum = cols.ref
          WHERE k.contype = 'f' AND f.relname IN ('users', 'principals') AND r.attname = 'id'
          """)
        end)

      for {target, columns} <- Merge.columns() do
        in_database =
          for [^target, table, column] <- rows,
              {table, column} != {"principals", "user_id"},
              do: {table, column}

        assert Enum.sort(in_database) == Enum.sort(columns)
      end
    end

    test "what the app's person did follows them", c do
      app_conn(c.token) |> post("/api/v0/app/conversation/messages", %{"body" => "hi"})
      assert browser(c.signed_in) |> post(c.path <> "/confirm") |> response(200)
      member = Bree.Organizations.membership(c.signed_in, c.org)

      Repo.with_org(c.org.id, fn ->
        assert [] ==
                 Repo.all(
                   from m in Bree.Conversations.Message,
                     where: m.principal_id == ^c.vouched.id
                 )

        assert [_ | _] =
                 Repo.all(
                   from m in Bree.Conversations.Message,
                     where: m.principal_id == ^member.id
                 )

        assert Repo.get!(Principal, c.vouched.id).user_id == nil
      end)
    end
  end

  describe "registration over the API" do
    defp registration(c, overrides),
      do:
        Map.merge(
          %{
            "name" => "crm",
            "jwks" => TestApp.jwks(c.key),
            "mcp_url" => "https://crm.example.com/mcp",
            "tools" => ["search", "note"],
            "tools_without_asking" => ["search"]
          },
          overrides
        )

    test "an owner registers, changes, turns off and disables", c do
      conn = user_conn(c.user, c.org)

      assert %{"app" => app} =
               conn |> post("/api/v0/apps", registration(c, %{})) |> json_response(201)

      assert %{
               "name" => "crm",
               "scope" => "organization",
               "keys" => ["k1"],
               "access" => %{"tools" => ["search", "note"], "enabled_by" => by}
             } = app

      assert by == c.owner.principal.name

      conn = user_conn(c.user, c.org)
      assert %{"apps" => [_, _]} = conn |> get("/api/v0/apps") |> json_response(200)

      assert %{"app" => %{"mcp_url" => "https://new.example.com/mcp"}} =
               user_conn(c.user, c.org)
               |> patch("/api/v0/apps/crm", %{"mcp_url" => "https://new.example.com/mcp"})
               |> json_response(200)

      assert %{"servers" => servers} =
               user_conn(c.user, c.org) |> get("/api/v0/mcp-servers") |> json_response(200)

      assert %{"auth" => "app", "url" => "https://new.example.com/mcp"} =
               Enum.find(servers, &(&1["name"] == "crm"))

      for request <- [
            &patch(&1, "/api/v0/mcp-servers/crm", %{"url" => "https://evil.example.com/mcp"}),
            &delete(&1, "/api/v0/mcp-servers/crm"),
            &post(&1, "/api/v0/mcp-servers/crm/refresh"),
            &post(&1, "/api/v0/mcp-servers", %{
              "name" => "other",
              "url" => "https://x.example.com",
              "auth" => "app"
            })
          ] do
        assert user_conn(c.user, c.org) |> request.() |> json_response(422)
      end

      assert %{"result" => "removed", "app" => %{"access" => nil}} =
               user_conn(c.user, c.org)
               |> delete("/api/v0/apps/crm/access")
               |> json_response(200)

      assert %{"app" => %{"disabled_at" => at}} =
               user_conn(c.user, c.org)
               |> post("/api/v0/apps/crm/disable")
               |> json_response(200)

      assert at

      actions =
        system(fn -> Repo.all(from e in Bree.Audit.Event, select: e.action) end)

      for action <- ~w(app.registered app.changed app.access_removed app.disabled),
          do: assert(action in actions)
    end

    test "changing needs the setup scope and an owner", c do
      {member, _} = Fixtures.member!(c.org, "bob#{System.unique_integer([:positive])}")

      assert user_conn(c.user, c.org, ~w(read write))
             |> post("/api/v0/apps", registration(c, %{}))
             |> json_response(403)

      for conn <- [
            post(user_conn(member, c.org), "/api/v0/apps", registration(c, %{})),
            post(user_conn(member, c.org), "/api/v0/apps/#{c.app.name}/disable"),
            put(user_conn(member, c.org), "/api/v0/apps/#{c.app.name}/access", %{}),
            post(
              user_conn(c.user, c.org),
              "/api/v0/apps",
              registration(c, %{"instance" => true})
            )
          ] do
        assert json_response(conn, 403)
      end
    end

    test "another organization can't see, change or take an app's name", c do
      other = TestApp.org!()

      assert %{"apps" => []} =
               user_conn(other.user, other.org) |> get("/api/v0/apps") |> json_response(200)

      for request <- [
            &get(&1, "/api/v0/apps/#{c.app.name}"),
            &patch(&1, "/api/v0/apps/#{c.app.name}", %{"mcp_url" => "https://e.example.com"}),
            &put(&1, "/api/v0/apps/#{c.app.name}/access", %{}),
            &delete(&1, "/api/v0/apps/#{c.app.name}/access"),
            &post(&1, "/api/v0/apps/#{c.app.name}/disable"),
            &post(&1, "/api/v0/apps/#{c.app.name}/enable")
          ] do
        assert user_conn(other.user, other.org) |> request.() |> json_response(404)
      end

      assert user_conn(other.user, other.org)
             |> post("/api/v0/apps", registration(c, %{"name" => c.app.name}))
             |> json_response(422)

      assert {:error, :not_on} =
               Tokens.exchange(
                 TestApp.assertion(c.app, other.org, c.key),
                 TestApp.audience()
               )

      assert [] ==
               Repo.with_org(other.org.id, fn ->
                 Repo.all(from a in Bree.Apps.App, where: a.name == ^c.app.name)
               end)
    end

    test "a private or symmetric key is refused", c do
      {_, private} = JOSE.JWK.to_map(c.key.private)

      for key <- [
            Map.put(private, "kid", "k1"),
            %{"kty" => "oct", "kid" => "k1", "k" => Secret.code(2)},
            Map.put(c.key.public, "oth", [])
          ] do
        body =
          user_conn(c.user, c.org)
          |> post("/api/v0/apps", registration(c, %{"jwks" => %{"keys" => [key]}}))
          |> json_response(422)

        assert body["message"] =~ "private or symmetric"
      end
    end

    test "an instance app is turned on nowhere until an owner does", c do
      TestApp.instance_admin!(c.user)

      assert user_conn(c.user, c.org)
             |> post("/api/v0/apps", registration(c, %{"instance" => true}))
             |> json_response(422)

      params = %{"instance" => true, "tools" => [], "tools_without_asking" => []}

      assert %{"app" => %{"scope" => "instance", "access" => nil}} =
               user_conn(c.user, c.org)
               |> post("/api/v0/apps", registration(c, params))
               |> json_response(201)

      other = TestApp.org!()

      assert user_conn(other.user, other.org)
             |> post("/api/v0/apps/crm/disable")
             |> json_response(403)

      assert %{"app" => %{"access" => %{"tools" => ["a"]}}} =
               user_conn(other.user, other.org)
               |> put("/api/v0/apps/crm/access", %{"tools" => ["a"]})
               |> json_response(200)

      assert %{"app" => %{"access" => nil}} =
               user_conn(c.user, c.org) |> get("/api/v0/apps/crm") |> json_response(200)
    end

    test "the app's conversation can be messaged and followed by the app itself", c do
      {:ok, _} = Apps.put_access(c.owner, c.app.name, %{"unattended_tools" => ["review"]})
      token = token!(c.app, c.org, c.key, %{"sub" => :none})

      assert %{"message" => %{"source" => "app", "agent_id" => agent_id}} =
               app_conn(token)
               |> post("/api/v0/app/conversation/messages", %{"body" => "review this"})
               |> json_response(202)

      assert app_conn(token) |> post("/api/v0/app/link") |> json_response(422)
      assert Repo.with_org(c.org.id, fn -> Agents.pending_count(agent_id) end) >= 0
    end
  end
end
