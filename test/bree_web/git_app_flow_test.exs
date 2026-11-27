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
        pem: "-----BEGIN RSA PRIVATE KEY-----",
        owner: %{login: "someone"},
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
    assert html_response(conn, 200) =~ "https://github.com/apps/bree-dev/installations/new"

    assert %GitApp{slug: "bree-dev", owner: "someone", app_id: "42"} = App.get()
    assert {:ok, "ws"} = App.webhook_secret()

    assert {:ok, "-----BEGIN RSA PRIVATE KEY-----"} =
             InstanceSecrets.reveal("git.github.github.com.private_key")

    stored =
      Repo.system(fn ->
        Repo.get!(Bree.InstanceSecrets.Secret, "git.github.github.com.private_key")
      end)

    refute stored.ciphertext =~ "PRIVATE KEY"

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

  test "names and owners are checked", %{admin: admin} do
    assert html_response(get(signed_in(admin), "/git/github/app/new", %{owner: "a/b"}), 400) =~
             "Invalid owner"

    assert html_response(get(signed_in(admin), "/git/github/app/new", %{name: "<x>"}), 400) =~
             "Invalid name"
  end
end
