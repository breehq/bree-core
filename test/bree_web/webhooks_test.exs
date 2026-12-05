defmodule BreeWeb.WebhooksTest do
  use Bree.DataCase, async: true
  use Oban.Testing, repo: Bree.Repo.Postgres
  import Mox
  import Plug.Test
  import Plug.Conn

  alias Bree.{Fixtures, InstanceSecrets}
  alias Bree.Jobs.Push

  @secret "whsec-test"
  @body ~s({"action":"opened","installation":{"id":1}})

  defp sign(body, secret \\ @secret),
    do: "sha256=" <> Base.encode16(:crypto.mac(:hmac, :sha256, secret, body), case: :lower)

  defp deliver(body, headers) do
    conn = conn(:post, "/webhooks/github", body)
    conn = Enum.reduce(headers, conn, fn {k, v}, c -> put_req_header(c, k, v) end)
    BreeWeb.Webhooks.call(conn, BreeWeb.Webhooks.init([]))
  end

  defp headers(body, overrides \\ []) do
    Keyword.merge(
      [
        "x-hub-signature-256": sign(body),
        "x-github-event": "pull_request",
        "x-github-delivery": Ecto.UUID.generate()
      ],
      overrides
    )
    |> Enum.map(fn {k, v} -> {to_string(k), v} end)
  end

  defp configure, do: InstanceSecrets.put("git.github.github.com.webhook_secret", @secret, nil)

  test "without a configured secret, every delivery is refused" do
    assert deliver(@body, headers(@body)).status == 503
  end

  describe "with a secret" do
    setup do
      configure()
      :ok
    end

    test "a signed delivery is accepted once; its replay is dropped" do
      h = headers(@body)
      assert deliver(@body, h).status == 202
      assert deliver(@body, h).status == 200
    end

    test "a push is owed to each repository it moved, once, and tried until it's handled" do
      {:ok, org} = Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})
      {_, owner} = Fixtures.member!(org, "ada", "owner")
      repo = Fixtures.github!(org, owner)
      Fixtures.stub_github([])

      Repo.with_org(org.id, fn ->
        Repo.insert!(%Bree.Accounts.Principal{
          org_id: org.id,
          kind: "bree",
          handle: "bree",
          name: "Bree"
        })
      end)

      push = ~s({"ref":"refs/heads/main","deleted":false,"repository":{"id":555}})
      h = headers(push, "x-github-event": "push")
      assert deliver(push, h).status == 202
      assert deliver(push, h).status == 200

      args = %{org_id: org.id, repository_id: repo.id, branch: "main"}
      assert [job] = all_enqueued(worker: Push, args: args)

      expect(Bree.BuilderMock, :fetch_git, fn _, _, "main", _ ->
        {:error, %{status: 503, error: "unavailable", message: "the builder is down"}}
      end)

      assert {:error, "fetching main of acme/api failed" <> _} = perform_job(Push, job.args)

      expect(Bree.BuilderMock, :fetch_git, fn _, _, "main", _ ->
        {:ok, %{tree: "t", commit: "c", ref: "refs/heads/main", environments: [], digests: %{}}}
      end)

      assert :ok = perform_job(Push, job.args)
    end

    test "an unsigned, missigned or tampered delivery is refused" do
      assert deliver(@body, headers(@body) |> List.keydelete("x-hub-signature-256", 0)).status ==
               401

      assert deliver(@body, headers(@body, "x-hub-signature-256": sign(@body, "wrong"))).status ==
               401

      assert deliver(@body <> " ", headers(@body)).status == 401
      assert deliver(@body, headers(@body, "x-hub-signature-256": "sha1=abc")).status == 401

      assert deliver(
               @body,
               headers(@body, "x-hub-signature-256": "sha256=" <> String.duplicate("z", 64))
             ).status == 401
    end

    test "a signed delivery without a valid id or event is refused" do
      assert deliver(@body, headers(@body, "x-github-delivery": "../x")).status == 401
      assert deliver(@body, headers(@body) |> List.keydelete("x-github-event", 0)).status == 401
    end

    test "a signed body that isn't a JSON object is refused" do
      assert deliver("[1]", headers("[1]")).status == 400
    end

    test "a body over the limit is refused before it's checked" do
      big = :binary.copy("a", 25 * 1024 * 1024 + 1)
      assert deliver(big, headers("")).status == 413
    end
  end

  test "nothing else is served" do
    configure()

    for {method, path} <- [
          {:get, "/"},
          {:get, "/webhooks/github"},
          {:post, "/webhooks/unknown"},
          {:post, "/webhooks/github/x"},
          {:post, "/api/v0/me"},
          {:get, "/signin"},
          {:post, "/mcp"},
          {:post, "/internal/v0/credentials"}
        ] do
      conn = BreeWeb.Webhooks.call(conn(method, path, @body), BreeWeb.Webhooks.init([]))
      assert conn.status == 404, "#{method} #{path} answered #{conn.status}"
    end
  end

  describe "Slack" do
    defp slack(path, body, headers) do
      conn = conn(:post, path, body)
      conn = Enum.reduce(headers, conn, fn {k, v}, c -> put_req_header(c, k, v) end)
      BreeWeb.Webhooks.call(conn, BreeWeb.Webhooks.init([]))
    end

    defp slack_headers(body, secret \\ "slack-secret") do
      ts = Integer.to_string(System.os_time(:second))
      mac = :crypto.mac(:hmac, :sha256, secret, "v0:#{ts}:" <> body)

      [
        {"x-slack-request-timestamp", ts},
        {"x-slack-signature", "v0=" <> Base.encode16(mac, case: :lower)}
      ]
    end

    @challenge ~s({"type":"url_verification","challenge":"abc"})

    test "is refused until the app exists, then only signed requests get in" do
      assert slack("/webhooks/slack/events", @challenge, slack_headers(@challenge)).status == 503

      InstanceSecrets.put("slack.signing_secret", "slack-secret", nil)

      conn = slack("/webhooks/slack/events", @challenge, slack_headers(@challenge))
      assert {conn.status, conn.resp_body} == {200, "abc"}

      assert slack("/webhooks/slack/events", @challenge, slack_headers(@challenge, "wrong")).status ==
               401

      assert slack("/webhooks/slack/events", @challenge, []).status == 401

      assert slack("/webhooks/slack/interactions", "payload=x", slack_headers("payload=x")).status ==
               400

      assert slack("/webhooks/slack/other", @challenge, slack_headers(@challenge)).status == 404
    end
  end
end
