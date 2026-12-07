defmodule BreeWeb.GitAppFlowTest do
  use BreeWeb.ConnCase, async: false

  alias Bree.{GitApp, InstanceSecrets, Repo}
  alias Bree.GitProviders.GitHub.App
  alias Bree.People.{InstanceAdmin, User}

  setup do
    Application.put_env(:bree, :webhook_url, "https://hooks.example.test")
    on_exit(fn -> Application.delete_env(:bree, :webhook_url) end)

    user =
      Repo.system(fn ->
        user = Repo.insert!(%User{name: "Admin"})
        Repo.insert!(%InstanceAdmin{user_id: user.id, granted_at: DateTime.utc_now()})
        user
      end)

    %{admin: user}
  end

  defp signed_in(user), do: build_conn() |> init_test_session(user_id: user.id)

  defp stub_conversion do
    Req.Test.stub(App, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/app-manifests/c0de/conversions"

      conn
      |> Plug.Conn.put_status(201)
      |> Req.Test.json(%{
        id: 42,
        slug: "bree-dev",
        name: "Bree dev",
        client_id: "Iv1.abc",
        client_secret: "cs",
        webhook_secret: "ws",
        pem: "test-private-key",
        owner: %{login: "someone", type: "User"},
        html_url: "https://github.com/apps/bree-dev"
      })
    end)
  end

  defp start(conn, query \\ %{}) do
    conn = get(conn, "/git/github/app/new", query)
    html = html_response(conn, 200)
    [_, action] = Regex.run(~r/form method="post" action="([^"]+)"/, html)
    state = action |> URI.parse() |> Map.get(:query) |> URI.decode_query() |> Map.fetch!("state")
    {conn, html, state}
  end

  test "an instance admin creates the app; its secrets are sealed", %{admin: admin} do
    {conn, html, state} = start(signed_in(admin), %{name: "Bree dev", owner: "acme"})
    assert html =~ "https://github.com/organizations/acme/settings/apps/new?state="
    assert html =~ "https://hooks.example.test/webhooks/github"

    assert ["form-action 'self' https://github.com" <> _] =
             conn
             |> get_resp_header("content-security-policy")
             |> Enum.flat_map(&Regex.run(~r/form-action[^;]+/, &1))

    stub_conversion()
    conn = get(conn, "/git/github/app/created", %{code: "c0de", state: state})
    html = html_response(conn, 200)
    assert html =~ "https://github.com/apps/bree-dev/installations/new"
    assert html =~ "https://github.com/settings/apps/bree-dev/permissions"

    assert %GitApp{slug: "bree-dev", owner: "someone", app_id: "42"} = App.get()
    assert {:ok, "ws"} = App.webhook_secret()

    assert {:ok, "test-private-key"} =
             InstanceSecrets.reveal("git.github.github.com.private_key")

    stored =
      Repo.system(fn ->
        Repo.get!(Bree.InstanceSecrets.Secret, "git.github.github.com.private_key")
      end)

    refute stored.ciphertext =~ "test-private-key"

    assert html_response(get(signed_in(admin), "/git/github/app/new"), 409) =~ "Already set up"
  end

  test "the callback needs this browser's state", %{admin: admin} do
    {conn, _html, _state} = start(signed_in(admin))

    assert html_response(
             get(conn, "/git/github/app/created", %{code: "c0de", state: "forged"}),
             400
           ) =~ "Stale link"

    assert html_response(
             get(signed_in(admin), "/git/github/app/created", %{code: "c0de", state: "x"}),
             400
           ) =~
             "Stale link"

    assert App.get() == nil
  end

  test "only a signed-in instance admin may start", %{admin: _} do
    assert html_response(get(build_conn(), "/git/github/app/new"), 401) =~ "Sign in first"

    other = Repo.system(fn -> Repo.insert!(%User{name: "Member"}) end)
    assert html_response(get(signed_in(other), "/git/github/app/new"), 403) =~ "Not allowed"
  end

  test "on a fresh install, the setup code's sign-up creates the app and signs in with it" do
    code = Bree.Auth.SetupCodes.issue()

    device =
      build_conn()
      |> post("/api/v0/auth/device", %{client_label: "bree on laptop", setup_code: code})
      |> json_response(200)

    conn = get(build_conn(), "/device", %{code: device["user_code"]}) |> get("/device")
    assert redirected_to(conn) == "/signin"
    html = conn |> get("/signin") |> html_response(200)
    assert html =~ "Create the GitHub App"
    refute html =~ "Continue with GitHub"

    {conn, html, state} = start(conn, %{owner: ""})
    assert html =~ "https://github.com/settings/apps/new?state="
    assert html =~ "you'll sign in with it"
    assert html =~ "Bree www.example.com"

    stub_conversion()
    conn = get(conn, "/git/github/app/created", %{code: "c0de", state: state})
    html = html_response(conn, 200)
    assert html =~ "https://github.com/settings/apps/bree-dev/permissions"
    assert html =~ ~s(href="/auth/github")
    assert %GitApp{slug: "bree-dev", created_by_id: nil} = App.get()

    conn = get(conn, "/auth/github")
    location = redirected_to(conn)
    assert location =~ "client_id=Iv1.abc"
    query = location |> URI.parse() |> Map.get(:query) |> URI.decode_query()

    Req.Test.stub(Bree.Auth.Providers.GitHub, fn conn ->
      case conn.request_path do
        "/login/oauth/access_token" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert %{"client_id" => "Iv1.abc", "client_secret" => "cs"} = URI.decode_query(body)
          Req.Test.json(conn, %{access_token: "ghu_test"})

        "/user" ->
          Req.Test.json(conn, %{id: 1, login: "ada", name: "Ada"})

        "/user/emails" ->
          Req.Test.json(conn, [%{email: "ada@acme.test", verified: true}])
      end
    end)

    conn = get(conn, "/auth/github/callback", %{code: "c", state: query["state"]})
    assert redirected_to(conn) == "/device"
    html = conn |> get("/device") |> html_response(200)
    csrf = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, html) |> List.last()
    conn = post(conn, "/device/approve", %{"_csrf_token" => csrf})
    assert html_response(conn, 200) =~ "You&#39;re signed in"

    ada = Repo.system(fn -> Repo.get_by!(User, name: "Ada") end)
    assert Bree.People.instance_admin?(ada)
  end

  test "an app without email access says where to grant it" do
    Bree.Fixtures.github_app!()
    conn = get(build_conn(), "/auth/github")
    query = redirected_to(conn) |> URI.parse() |> Map.get(:query) |> URI.decode_query()

    Req.Test.stub(Bree.Auth.Providers.GitHub, fn conn ->
      case conn.request_path do
        "/login/oauth/access_token" -> Req.Test.json(conn, %{access_token: "ghu_test"})
        "/user" -> Req.Test.json(conn, %{id: 1, login: "ada", name: "Ada"})
        "/user/emails" -> conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{message: "no"})
      end
    end)

    html =
      conn
      |> get("/auth/github/callback", %{code: "c", state: query["state"]})
      |> html_response(403)

    assert html =~ "https://github.com/settings/apps/bree-test/permissions"
    assert html =~ "Email addresses"
  end

  test "on a fresh install, a sign-in whose link expired says to sign up again" do
    Bree.Fixtures.github_app!()
    Repo.system(fn -> Repo.delete_all(InstanceAdmin) end)
    conn = get(build_conn(), "/auth/github")
    query = redirected_to(conn) |> URI.parse() |> Map.get(:query) |> URI.decode_query()

    Req.Test.stub(Bree.Auth.Providers.GitHub, fn conn ->
      case conn.request_path do
        "/login/oauth/access_token" -> Req.Test.json(conn, %{access_token: "ghu_test"})
        "/user" -> Req.Test.json(conn, %{id: 1, login: "ada", name: "Ada"})
        "/user/emails" -> Req.Test.json(conn, [%{email: "ada@acme.test", verified: true}])
      end
    end)

    html =
      conn
      |> get("/auth/github/callback", %{code: "c", state: query["state"]})
      |> html_response(403)

    assert html =~ "This install isn&#39;t set up yet"
    assert html =~ "bree auth signup --setup-code"
    refute html =~ "invitation"
  end

  test "without a setup code, a stranger can't create the app" do
    device =
      build_conn() |> post("/api/v0/auth/device", %{client_label: "x"}) |> json_response(200)

    conn = get(build_conn(), "/device", %{code: device["user_code"]}) |> get("/device")
    html = conn |> get("/signin") |> html_response(200)
    refute html =~ "Create the GitHub App"
    assert html =~ "no way to sign in yet"
    assert conn |> get("/git/github/app/new") |> html_response(401) =~ "Sign in first"
  end

  test "an install GitHub can't reach gets an app without webhooks", %{admin: admin} do
    Application.put_env(:bree, :webhook_url, "http://localhost:8480")
    {conn, html, state} = start(signed_in(admin))
    assert html =~ "none: GitHub can't reach this address"
    refute html =~ "hook_attributes"

    Req.Test.stub(App, fn conn ->
      conn
      |> Plug.Conn.put_status(201)
      |> Req.Test.json(%{
        id: 42,
        slug: "bree-local",
        name: "Bree local",
        client_id: "Iv1.abc",
        client_secret: "cs",
        pem: "test-private-key",
        owner: %{login: "acme", type: "Organization"},
        html_url: "https://github.com/apps/bree-local"
      })
    end)

    conn = get(conn, "/git/github/app/created", %{code: "c0de", state: state})
    html = html_response(conn, 200)
    assert html =~ "Created Bree local"
    assert html =~ "https://github.com/organizations/acme/settings/apps/bree-local/permissions"
    assert {:error, :not_found} = App.webhook_secret()
  end

  test "only public addresses get a webhook" do
    for url <- ~w(https://hooks.acme.com http://203.0.113.9), do: assert(App.public?(url))

    for url <-
          ~w(http://localhost:8480 http://127.0.0.1 http://10.1.2.3 http://192.168.1.5 http://172.20.0.1 http://[::1]:80 http://bree.local http://x.internal),
        do: refute(App.public?(url))
  end

  test "names and owners are checked", %{admin: admin} do
    assert html_response(get(signed_in(admin), "/git/github/app/new", %{owner: "a/b"}), 400) =~
             "Invalid owner"

    assert html_response(get(signed_in(admin), "/git/github/app/new", %{name: "<x>"}), 400) =~
             "Invalid name"
  end
end
