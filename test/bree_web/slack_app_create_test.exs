defmodule BreeWeb.SlackAppCreateTest do
  use BreeWeb.ConnCase, async: false

  alias Bree.{Fixtures, InstanceSecrets, Repo}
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

    %{admin: admin}
  end

  defp create(admin) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> Fixtures.token!(admin, ~w(read write setup)))
    |> post("/api/v0/slack/app", %{configuration_token: "xoxe.xoxp-test"})
  end

  defp manifest(conn) do
    {:ok, body, _} = Plug.Conn.read_body(conn)
    body |> URI.decode_query() |> Map.fetch!("manifest") |> Jason.decode!()
  end

  defp stub(update) do
    test = self()

    Req.Test.stub(Bree.Slack.API, fn conn ->
      case conn.request_path do
        "/api/apps.manifest.create" ->
          send(test, {:created, manifest(conn)})

          Req.Test.json(conn, %{
            ok: true,
            app_id: "A9",
            credentials: %{client_id: "9.9", client_secret: "cs", signing_secret: "ss"}
          })

        "/api/apps.manifest.update" ->
          send(test, {:updated, manifest(conn), InstanceSecrets.reveal("slack.signing_secret")})
          update.(conn)
      end
    end)
  end

  test "Slack checks the events URL only once Bree holds the signing secret", %{admin: admin} do
    stub(&Req.Test.json(&1, %{ok: true, app_id: "A9"}))

    body = admin |> create() |> json_response(201)
    assert body["app"]["app_id"] == "A9"
    assert body["events_url"] == %{"verified" => true}

    assert_received {:created, first}
    refute Map.has_key?(first["settings"], "event_subscriptions")

    assert_received {:updated, full, {:ok, "ss"}}

    assert full["settings"]["event_subscriptions"]["request_url"] ==
             "https://hooks.example.test/webhooks/slack/events"
  end

  test "an events URL Slack can't verify is reported; the app still exists", %{admin: admin} do
    stub(&Req.Test.json(&1, %{ok: false, error: "invalid_manifest"}))

    body = admin |> create() |> json_response(201)
    assert body["events_url"] == %{"verified" => false, "error" => "invalid_manifest"}
    assert Bree.Slack.app().app_id == "A9"
  end

  test "an admin brings the app's manifest up to date, with its scopes", %{admin: admin} do
    stub(&Req.Test.json(&1, %{ok: true, app_id: "A9"}))
    admin |> create() |> json_response(201)
    assert_received {:updated, _, _}

    body =
      build_conn()
      |> put_req_header(
        "authorization",
        "Bearer " <> Fixtures.token!(admin, ~w(read write setup))
      )
      |> patch("/api/v0/slack/app", %{configuration_token: "xoxe.xoxp-test"})
      |> json_response(200)

    assert body["app"]["app_id"] == "A9"
    assert "groups:read" in body["scopes"]
    assert_received {:updated, manifest, _}
    assert "channels:read" in manifest["oauth_config"]["scopes"]["bot"]
    assert "groups:read" in manifest["oauth_config"]["scopes"]["bot"]

    {member, _} =
      Fixtures.member!(
        elem(Fixtures.create_organization(%{name: "O", slug: "o", atespace: "o"}), 1),
        "pat"
      )

    build_conn()
    |> put_req_header("authorization", "Bearer " <> Fixtures.token!(member, ~w(read write setup)))
    |> patch("/api/v0/slack/app", %{configuration_token: "xoxe.xoxp-test"})
    |> json_response(403)
  end
end
