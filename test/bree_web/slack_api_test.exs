defmodule BreeWeb.SlackApiTest do
  use BreeWeb.ConnCase, async: false

  alias Bree.{Fixtures, Repo}

  setup do
    {:ok, org} = Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})
    {ada, ada_p} = Fixtures.member!(org, "ada", "owner")
    {bob, _} = Fixtures.member!(org, "bob")

    Repo.system(fn ->
      Repo.insert!(%Bree.Slack.App{
        app_id: "A1",
        client_id: "1.2",
        name: "Bree",
        created_by_id: ada.id
      })
    end)

    Repo.with_org(org.id, fn ->
      Repo.insert!(%Bree.Slack.Connection{
        org_id: org.id,
        team_id: "T1",
        team_name: "Acme Slack",
        app_id: "A1",
        bot_user_id: "UBOT",
        status: "active",
        keyring: "local",
        bot_token: "sealed",
        installed_by_id: ada_p.id
      })
    end)

    %{ada: ada, bob: bob}
  end

  defp api(user, scopes \\ ~w(read write setup)) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> Fixtures.token!(user, scopes))
    |> put_req_header("bree-org", "acme")
  end

  test "an owner sees the app, the organization's workspaces and where to connect one", %{
    ada: ada
  } do
    body = ada |> api() |> get("/api/v0/slack") |> json_response(200)
    assert body["app"]["app_id"] == "A1"
    assert [%{"team_id" => "T1", "team" => "Acme Slack"}] = body["connections"]
    assert body["install_url"] =~ "/slack/install?org=acme"
  end

  test "a member sees the workspaces but can't connect one", %{bob: bob} do
    body = bob |> api(~w(read)) |> get("/api/v0/slack") |> json_response(200)
    assert [%{"team_id" => "T1"}] = body["connections"]
    assert body["install_url"] == false
  end
end
