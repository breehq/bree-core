defmodule BreeWeb.GitAppWebhookTest do
  use BreeWeb.ConnCase, async: false

  alias Bree.{Fixtures, InstanceSecrets, Repo}
  alias Bree.GitProviders.GitHub.App
  alias Bree.People.{InstanceAdmin, User}

  setup do
    Application.put_env(:bree, :webhook_url, "https://hooks.example.test")
    on_exit(fn -> Application.delete_env(:bree, :webhook_url) end)

    admin =
      Repo.system(fn ->
        user = Repo.insert!(%User{name: "Admin"})
        Repo.insert!(%InstanceAdmin{user_id: user.id, granted_at: DateTime.utc_now()})
        user
      end)

    Fixtures.github_app!(admin.id)
    pem = JOSE.JWK.generate_key({:rsa, 2048}) |> JOSE.JWK.to_pem() |> elem(1)
    :ok = InstanceSecrets.put("git.github.github.com.private_key", pem, nil)
    %{admin: admin}
  end

  defp call(user, body \\ %{}) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> Fixtures.token!(user, ~w(read write setup)))
    |> post("/api/v0/git/app/webhook", body)
  end

  test "an admin points the app's webhook at the server; Bree keeps its new secret", %{
    admin: admin
  } do
    test = self()

    Req.Test.stub(App, fn conn ->
      case {conn.method, conn.request_path} do
        {"PATCH", "/app/hook/config"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:config, Jason.decode!(body)})
          Req.Test.json(conn, %{url: "x"})

        {"GET", "/app"} ->
          Req.Test.json(conn, %{events: ["push", "pull_request"]})
      end
    end)

    body = admin |> call() |> json_response(200)
    assert body["webhook"]["url"] == "https://hooks.example.test/webhooks/github"

    assert Enum.sort(body["webhook"]["missing_events"]) ==
             ~w(check_run check_suite issue_comment issues pull_request_review pull_request_review_comment status workflow_run)

    assert body["webhook"]["settings_url"] =~ "/settings/apps/bree-test"

    assert_received {:config,
                     %{"url" => "https://hooks.example.test/webhooks/github", "secret" => secret}}

    assert byte_size(secret) == 64
    assert InstanceSecrets.reveal("git.github.github.com.webhook_secret") == {:ok, secret}
  end

  test "a private URL is refused before anything changes", %{admin: admin} do
    Req.Test.stub(App, fn _ -> flunk("GitHub shouldn't be called") end)
    assert admin |> call(%{url: "http://localhost:8480/webhooks/github"}) |> json_response(400)
  end

  test "someone who isn't an admin can't change it" do
    user = Repo.system(fn -> Repo.insert!(%User{name: "Bob"}) end)
    assert user |> call() |> json_response(403)
  end
end
