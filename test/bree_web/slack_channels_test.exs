defmodule BreeWeb.SlackChannelsTest do
  use BreeWeb.ConnCase, async: false

  alias Bree.{Fixtures, InstanceSecrets, People, Repo, Scope, Slack}
  alias Bree.Tools.Context

  @team "T0TEAM"

  setup do
    Req.Test.set_req_test_to_shared()
    Slack.Channels.clear()
    on_exit(&Slack.Channels.clear/0)

    {:ok, org} = Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})
    {ada, ada_p} = Fixtures.member!(org, "ada", "owner")
    {bob, bob_p} = Fixtures.member!(org, "bob")

    Repo.system(fn ->
      Repo.insert!(%Slack.App{
        app_id: "A1",
        client_id: "1.2",
        name: "Bree",
        created_by_id: ada.id
      })
    end)

    InstanceSecrets.put("slack.client_secret", "client-secret", nil)
    stub_slack()

    Repo.with_org(org.id, fn ->
      {:ok, _} = Slack.install(Scope.new(org, ada_p), "code", "https://bree.test/slack/installed")
    end)

    {:ok, _} =
      People.link_identity(bob.id, %{provider: "slack:" <> @team, subject: "UBOB", login: "bob"})

    %{org: org, ada: ada, ada_p: ada_p, bob: bob, bob_p: bob_p}
  end

  defp stub_slack(answers \\ %{}) do
    test = self()

    Req.Test.stub(Slack.API, fn conn ->
      method = conn.request_path |> String.split("/") |> List.last()
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)
      send(test, {:slack, method, params})
      Req.Test.json(conn, Map.get_lazy(answers, method, fn -> default(method, params) end))
    end)
  end

  defp default("oauth.v2.access", _),
    do: %{
      ok: true,
      access_token: "xoxb-1",
      refresh_token: "xoxe-1",
      expires_in: 43_200,
      bot_user_id: "UBREE",
      app_id: "A1",
      team: %{id: @team, name: "Acme Slack"},
      is_enterprise_install: false
    }

  defp default("conversations.list", %{"cursor" => "page2"}),
    do: %{
      ok: true,
      channels: [
        %{id: "C0SECRET", name: "pr-secret", is_private: true, is_member: true},
        %{id: "C0OTHER", name: "leadership", is_private: true, is_member: true}
      ],
      response_metadata: %{next_cursor: ""}
    }

  defp default("conversations.list", _),
    do: %{
      ok: true,
      channels: [
        %{id: "C0REVIEW", name: "pr-reviews", is_private: false, is_member: true},
        %{id: "C0GENERAL", name: "general", is_private: false, is_member: false}
      ],
      response_metadata: %{next_cursor: "page2"}
    }

  defp default("conversations.members", %{"channel" => "C0SECRET"}),
    do: %{ok: true, members: ["UBOB", "UBREE"]}

  defp default("conversations.members", _), do: %{ok: true, members: ["UBREE"]}
  defp default(_, _), do: %{ok: true}

  defp api(user, scopes \\ ~w(read)) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> Fixtures.token!(user, scopes))
    |> put_req_header("bree-org", "acme")
  end

  test "lists the workspace's channels across pages, private ones only to people in them",
       ctx do
    body = ctx.bob |> api() |> get("/api/v0/slack/channels") |> json_response(200)

    assert body["channels"] == [
             %{
               "id" => "C0GENERAL",
               "name" => "general",
               "private" => false,
               "bree_member" => false
             },
             %{
               "id" => "C0REVIEW",
               "name" => "pr-reviews",
               "private" => false,
               "bree_member" => true
             },
             %{
               "id" => "C0SECRET",
               "name" => "pr-secret",
               "private" => true,
               "bree_member" => true
             }
           ]

    assert_received {:slack, "conversations.list", %{"exclude_archived" => "true"} = first}
    assert first["types"] == "public_channel,private_channel"
    assert_received {:slack, "conversations.list", %{"cursor" => "page2"}}

    # Ada hasn't linked Slack: no private channel is hers to see.
    body = ctx.ada |> api() |> get("/api/v0/slack/channels?name=%23PR") |> json_response(200)
    assert [%{"name" => "pr-reviews"}] = body["channels"]
    refute_received {:slack, "conversations.list", _}
  end

  test "the slack_channels tool lists them for front and task agents", ctx do
    tool = Bree.Tools.Slack.Channels

    for kind <- ["front", "task"] do
      assert Bree.Tools.Tool.offered?(tool, %Context{
               agent: %Bree.Agents.Agent{kind: kind},
               org: ctx.org
             })
    end

    refute Bree.Tools.Tool.offered?(tool, %Context{
             agent: %Bree.Agents.Agent{kind: "run"},
             org: ctx.org
           })

    ctx_for = fn p ->
      %Context{agent: %Bree.Agents.Agent{kind: "front"}, org: ctx.org, principal: p}
    end

    Repo.with_org(ctx.org.id, fn ->
      assert {:ok, %{"channels" => [%{id: "C0REVIEW"}, %{id: "C0SECRET", private: true}]}} =
               tool.call(ctx_for.(ctx.bob_p), %{"name" => "pr"})

      assert {:ok, %{"channels" => [%{id: "C0REVIEW"}]}} =
               tool.call(ctx_for.(nil), %{"name" => "pr"})
    end)
  end

  test "a missing scope says which, and how to add it", ctx do
    stub_slack(%{
      "conversations.list" => %{ok: false, error: "missing_scope", needed: "groups:read"}
    })

    body = ctx.bob |> api() |> get("/api/v0/slack/channels") |> json_response(502)

    assert body["message"] ==
             "Bree's Slack app lacks the groups:read scope. An instance admin adds it with " <>
               "bree slack app update, then an owner approves it for the workspace with bree slack connect"
  end

  test "without a connected workspace, it says so", ctx do
    Repo.with_org(ctx.org.id, fn -> Repo.delete_all(Slack.Connection) end)
    body = ctx.bob |> api() |> get("/api/v0/slack/channels") |> json_response(409)
    assert body["message"] =~ "no Slack workspace connected"
  end

  test "Bree asks workspaces for the channel scopes" do
    assert "channels:read" in Slack.bot_scopes()
    assert "groups:read" in Slack.bot_scopes()

    manifest = Slack.manifest("Bree", "https://bree.test", "https://hooks.test")
    assert "groups:read" in manifest.oauth_config.scopes.bot
  end
end
