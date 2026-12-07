defmodule BreeWeb.InviteLinkTest do
  use BreeWeb.ConnCase, async: false

  alias Bree.{Fixtures, Invitations, Repo, Scope}

  setup do
    Fixtures.github_app!()
    {:ok, org} = Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})
    {ada_user, ada} = Fixtures.member!(org, "ada", "owner")
    %{org: org, ada_user: ada_user, scope: Scope.new(org, ada)}
  end

  defp invite(%{org: org, scope: scope}, email) do
    {:ok, _, _, token} =
      Repo.with_org(org.id, fn -> Invitations.create(scope, %{email: email}) end)

    token
  end

  defp csrf(html), do: Regex.run(~r/name="_csrf_token" value="([^"]+)"/, html) |> List.last()

  defp github_sign_in(conn, id, login, email) do
    conn = get(conn, "/auth/github")
    state = redirected_to(conn) |> URI.parse() |> Map.get(:query) |> URI.decode_query()

    Req.Test.stub(Bree.Auth.Providers.GitHub, fn c ->
      case c.request_path do
        "/login/oauth/access_token" -> Req.Test.json(c, %{access_token: "ghu_test"})
        "/user" -> Req.Test.json(c, %{id: id, login: login, name: String.capitalize(login)})
        "/user/emails" -> Req.Test.json(c, [%{email: email, verified: true}])
      end
    end)

    get(conn, "/auth/github/callback", %{code: "c", state: state["state"]})
  end

  test "a link leads someone new through signing in to joining, once", ctx do
    token = invite(ctx, "bob@acme.test")

    html = build_conn() |> get("/invite/#{token}") |> html_response(200)
    assert html =~ "Join Acme on Bree"
    assert html =~ "Ada invited <strong>bob@acme.test</strong>"
    assert html =~ "Sign in to accept"

    conn = get(build_conn(), "/invite/#{token}/signin")
    assert redirected_to(conn) == "/signin"

    conn = github_sign_in(conn, 2, "bob", "bob@acme.test")
    assert redirected_to(conn) == "/invite/#{token}"

    html = conn |> get("/invite/#{token}") |> html_response(200)
    assert html =~ "Join as Bob"

    conn = post(conn, "/invite/#{token}/accept", %{"_csrf_token" => csrf(html)})
    html = html_response(conn, 200)
    assert html =~ "You've joined Acme"
    assert html =~ "bree auth login --server"

    bob = Repo.system(fn -> Repo.get_by!(Bree.People.User, name: "Bob") end)
    assert {:ok, %{principal: %{role: "member"}}} = Bree.Organizations.scope_for(bob, "acme")

    assert build_conn() |> get("/invite/#{token}") |> html_response(404) =~
             "This link doesn&#39;t work"
  end

  test "the wrong account can't use a link", ctx do
    token = invite(ctx, "bob@acme.test")

    {:ok, other} =
      Fixtures.create_organization(%{name: "Other", slug: "other", atespace: "other"})

    {zed, _} = Fixtures.member!(other, "zed")
    conn = build_conn() |> init_test_session(user_id: zed.id)

    html = conn |> get("/invite/#{token}") |> html_response(200)
    assert html =~ "whose verified emails don't include bob@acme.test"

    conn = post(conn, "/invite/#{token}/accept", %{"_csrf_token" => csrf(html)})
    assert html_response(conn, 403) =~ "isn&#39;t one of your verified emails"
    assert {:error, :not_a_member} = Bree.Organizations.scope_for(zed, "acme")
  end

  test "someone signing in from a link with another email is told so", ctx do
    token = invite(ctx, "bob@acme.test")
    conn = get(build_conn(), "/invite/#{token}/signin")
    conn = github_sign_in(conn, 3, "eve", "eve@evil.test")
    assert html_response(conn, 403) =~ "isn&#39;t the invited one"
  end

  test "creating an invitation through the API returns its link", %{ada_user: ada_user} do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> Fixtures.token!(ada_user))
      |> put_req_header("bree-org", "acme")
      |> post("/api/v0/invitations", %{email: "bob@acme.test"})

    body = json_response(conn, 201)
    assert body["url"] =~ ~r"/invite/bi_[A-Za-z0-9_-]{43}$"
    assert body["slack"] == nil
    refute Map.has_key?(body["invitation"], "token_hash")
  end

  test "an invitation stands when sending it in Slack fails, and says why", %{ada_user: ada_user} do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> Fixtures.token!(ada_user))
      |> put_req_header("bree-org", "acme")
      |> post("/api/v0/invitations", %{email: "bob@acme.test", slack: "@bob"})

    body = json_response(conn, 201)
    assert body["url"] =~ "/invite/bi_"

    assert %{"status" => "failed", "error" => "the organization has no Slack workspace" <> _} =
             body["slack"]
  end
end
