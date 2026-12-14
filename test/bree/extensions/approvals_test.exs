defmodule Bree.Extensions.ApprovalsTest do
  use BreeWeb.ConnCase, async: false
  use Oban.Testing, repo: Bree.Repo.Postgres

  import Ecto.Query

  import Bree.TestExtensions
  import ExUnit.CaptureLog
  alias Bree.{Audit, Extensions, InstanceSecrets, People, Repo, Scope, Slack}
  alias Bree.Approvals.{Approval, Message}
  alias Bree.Extensions.{Approvals, Version}
  alias Bree.Jobs.ApprovalClosed

  @team "T0TEAM"

  setup do
    Req.Test.set_req_test_to_shared()
    Slack.Channels.clear()
    on_exit(&Slack.Channels.clear/0)

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {ada_user, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    {carol_user, carol} = Bree.Fixtures.member!(org, "carol", "owner")
    {bob_user, _bob} = Bree.Fixtures.member!(org, "bob")
    Repo.put_org(org.id)
    scope = Scope.new(org, ada)

    Repo.system(fn ->
      Repo.insert!(%Slack.App{
        app_id: "A1",
        client_id: "1.2",
        name: "Bree",
        created_by_id: ada_user.id
      })
    end)

    InstanceSecrets.put("slack.client_secret", "client-secret", nil)
    stub_slack()
    {:ok, connection} = Slack.install(scope, "code", "https://bree.test/slack/installed")

    for {user, slack} <- [{ada_user, "UADA"}, {carol_user, "UCAR"}, {bob_user, "UBOB"}] do
      {:ok, _} =
        People.link_identity(user.id, %{provider: "slack:" <> @team, subject: slack, login: slack})
    end

    flush()

    %{
      org: org,
      ada: ada,
      ada_user: ada_user,
      carol: carol,
      scope: scope,
      connection: connection
    }
  end

  defp flush do
    receive do
      {:slack, _, _} -> flush()
    after
      0 -> :ok
    end
  end

  # Slack's Web API: every call is reported to the test, and answered by `answers`
  # (a map of method to answer, or a function of the params) or a default.
  defp stub_slack(answers \\ %{}) do
    test = self()

    Req.Test.stub(Slack.API, fn conn ->
      method = conn.request_path |> String.split("/") |> List.last()
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)
      send(test, {:slack, method, params})

      answer =
        case Map.get(answers, method) do
          f when is_function(f, 1) -> f.(params)
          nil -> default(method, params)
          answer -> answer
        end

      Req.Test.json(conn, answer)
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

  defp default("chat.postMessage", %{"channel" => "U" <> rest}),
    do: %{ok: true, channel: "D" <> rest, ts: "1.#{System.unique_integer([:positive])}"}

  defp default("conversations.list", _),
    do: %{
      ok: true,
      channels: [%{id: "C0123456", name: "pr-reviews", is_private: false, is_member: true}]
    }

  defp default(_, _), do: %{ok: true}

  defp posting_manifest(slack \\ %{"post" => ["C0123456"]}) do
    manifest(%{
      "permissions" => %{
        "repositories" => ["acme/api"],
        "github" => %{"pull_requests" => "write", "contents" => "read"},
        "slack" => slack
      }
    })
  end

  defp register(ctx, manifest \\ posting_manifest(), url \\ "http://worker.test") do
    worker(manifest, fn _ -> %{} end)
    {:ok, v, _} = Extensions.register_url(ctx.scope, url, Extensions.new_worker_secret())
    v
  end

  defp click(ctx, user, decision, v) do
    payload = %{"user" => %{"id" => user}, "channel" => %{"id" => "D" <> user}}
    action = %{"action_id" => "bree_approval:#{action(decision)}:#{approval(v).id}"}
    Bree.Approvals.Slack.click(ctx.connection, payload, action)
  end

  defp action("approve"), do: "approve:approve"
  defp action("decline"), do: "decline"

  defp approval(v),
    do:
      Repo.one!(
        from a in Approval,
          where: a.kind == "extension_version" and a.subject_id == ^v.id,
          order_by: [desc: a.inserted_at],
          limit: 1
      )

  defp close_all do
    for job <- all_enqueued(worker: ApprovalClosed) do
      assert :ok = perform_job(ApprovalClosed, job.args)
    end
  end

  defp audit(action),
    do: Repo.all(from e in Audit.Event, where: e.action == ^action, order_by: e.inserted_at)

  test "every linked owner is asked, in human words with channel names", ctx do
    v = register(ctx)

    asked =
      for _ <- 1..2 do
        assert_received {:slack, "chat.postMessage", %{"channel" => channel, "text" => text} = p}
        assert p["blocks"] =~ "bree_approval:approve:approve:#{approval(v).id}"
        {channel, text}
      end

    refute_received {:slack, "chat.postMessage", _}
    assert asked |> Enum.map(&elem(&1, 0)) |> Enum.sort() == ["UADA", "UCAR"]

    {_, text} = hd(asked)
    assert text =~ "• GitHub: read and change pull requests"
    assert text =~ "• GitHub: read code"
    assert text =~ "• Slack: post in #pr-reviews (C0123456)"
    refute text =~ "pull_requests"

    assert_received {:slack, "conversations.list", %{"exclude_archived" => "true"} = list}
    assert list["types"] == "public_channel,private_channel"

    assert [%{data: %{"asked" => ["ada", "carol"], "failed" => []}}] =
             audit("extension.approval_requested")

    assert Repo.get!(Version, v.id).approval_error == nil
    assert Approvals.status([v]) == %{v.id => %{asked: ["ada", "carol"], error: nil}}

    # Names come from a cache: a second rendering doesn't ask Slack again.
    register(
      ctx,
      posting_manifest(%{"post" => ["C0123456"], "listen" => ["C0123456"]}),
      "http://w2.test"
    )

    refute_received {:slack, "conversations.list", _}
  end

  test "a click decides once; every owner's copy then shows the outcome without buttons", ctx do
    v = register(ctx)
    flush()

    assert :ok = click(ctx, "UCAR", "approve", v)
    assert Repo.get!(Version, v.id).status == "active"
    refute_received {:slack, "chat.postMessage", _}

    close_all()

    updates =
      for _ <- 1..2 do
        assert_received {:slack, "chat.update", %{"channel" => "D" <> _, "ts" => _} = u}
        u
      end

    for u <- updates do
      assert u["text"] =~ "Approved by *Carol*"
      assert u["text"] =~ "It's live."
      refute u["blocks"] =~ "bree_approval"
      assert u["blocks"] =~ "read and change pull requests"
    end

    assert Repo.all(from m in Message, where: is_nil(m.closed_at)) == []

    # The other owner's late click is refused, and told why.
    assert :ok = click(ctx, "UADA", "decline", v)
    assert_received {:slack, "chat.postMessage", %{"channel" => "DUADA", "text" => text}}
    assert text =~ "already active"
    assert Repo.get!(Version, v.id).status == "active"

    # A member can't decide.
    v2 = register(ctx, posting_manifest(), "http://w2.test")
    flush()
    assert :ok = click(ctx, "UBOB", "approve", v2)
    assert_received {:slack, "chat.postMessage", %{"text" => "Only an owner" <> _}}
    assert Repo.get!(Version, v2.id).status == "pending"
  end

  test "a decision from the CLI or API edits the messages too, and replaced versions say so",
       ctx do
    v1 = register(ctx)
    v2 = register(ctx, posting_manifest(), "http://w2.test")
    flush()

    {:ok, _} = Extensions.decline(Scope.new(ctx.org, ctx.carol), v1.id)
    v3 = register(ctx, posting_manifest(), "http://w3.test")
    flush()
    {:ok, _} = Extensions.approve(ctx.scope, v3.id)
    close_all()

    texts =
      for {:slack, "chat.update", u} <- collect(),
          do: {subject(Repo.get_by!(Message, ts: u["ts"])), u["text"]}

    assert [_, _] = for({id, t} <- texts, id == v1.id, t =~ "Declined by *Carol*", do: t)

    assert [_, _] =
             for(
               {id, t} <- texts,
               id == v2.id,
               t =~ "another version of *review-loop* went live",
               do: t
             )

    assert [_, _] = for({id, t} <- texts, id == v3.id, t =~ "Approved by *Ada*", do: t)
  end

  defp subject(m), do: Repo.get!(Approval, m.approval_id).subject_id

  defp collect(acc \\ []) do
    receive do
      {:slack, _, _} = m -> collect([m | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a message that can't be edited is tried again; one that's gone is let go", ctx do
    v = register(ctx)
    flush()
    {:ok, _} = Extensions.decline(ctx.scope, v.id)
    [job] = all_enqueued(worker: ApprovalClosed)

    stub_slack(%{
      "chat.update" => fn
        %{"channel" => "DADA"} -> %{ok: false, error: "message_not_found"}
        _ -> %{ok: false, error: "internal_error"}
      end
    })

    log =
      capture_log(fn ->
        assert {:error, _} = perform_job(ApprovalClosed, job.args)
      end)

    assert log =~ "editing an approval message failed"
    assert log =~ "can't be edited: message_not_found"

    assert [%Message{channel: "DCAR"}] =
             Repo.all(from m in Message, where: is_nil(m.closed_at))

    stub_slack()
    assert :ok = perform_job(ApprovalClosed, job.args)
    assert_received {:slack, "chat.update", %{"channel" => "DCAR"}}
    assert Repo.all(from m in Message, where: is_nil(m.closed_at)) == []
  end

  describe "when nobody can be asked" do
    setup ctx do
      Phoenix.PubSub.subscribe(Bree.PubSub, Bree.Activity.topic(ctx.org.id))
      :ok
    end

    test "with no owner linked, the version says why, the feed shows it and it's logged", ctx do
      Repo.system(fn ->
        Repo.delete_all(from i in Bree.People.Identity, where: i.subject in ["UADA", "UCAR"])
      end)

      log = capture_log(fn -> register(ctx) end)
      refute_received {:slack, "chat.postMessage", _}

      v = Repo.one!(from v in Version, where: v.status == "pending")
      assert v.approval_error =~ "no owner has linked their Slack account"
      assert log =~ "no owner could be asked to approve review-loop"

      assert [%{outcome: "error", data: %{"reason" => reason}}] =
               audit("extension.approval_undelivered")

      assert reason == v.approval_error

      assert_received {:activity,
                       %{
                         kind: "extension.lifecycle",
                         action: "approval_undelivered",
                         reason: ^reason,
                         version_id: version_id
                       }}

      assert version_id == v.id
      assert Approvals.status([v]) == %{v.id => %{asked: [], error: reason}}

      snap = Bree.Extensions.Feed.snapshot(ctx.org.id, DateTime.utc_now())
      assert [%{pending: [%{approval_error: ^reason}]}] = snap.extensions
    end

    test "with Slack disconnected, the version says so", ctx do
      Repo.update!(Ecto.Changeset.change(ctx.connection, status: "revoked"))
      capture_log(fn -> register(ctx) end)
      v = Repo.one!(from v in Version, where: v.status == "pending")
      assert v.approval_error =~ "Slack isn't connected"
    end

    test "a failed message to one owner is logged; when all fail, the version says so", ctx do
      stub_slack(%{
        "chat.postMessage" => fn
          %{"channel" => "UCAR"} -> %{ok: false, error: "user_not_found"}
          p -> default("chat.postMessage", p)
        end
      })

      log = capture_log(fn -> register(ctx) end)
      assert log =~ "asking carol to approve review-loop in Slack failed: user_not_found"

      assert [%{data: %{"asked" => ["ada"], "failed" => [%{"owner" => "carol"}]}}] =
               audit("extension.approval_requested")

      assert Repo.one!(from v in Version, where: v.status == "pending").approval_error == nil

      stub_slack(%{"chat.postMessage" => %{ok: false, error: "channel_not_found"}})

      log =
        capture_log(fn -> register(ctx, posting_manifest(), "http://w2.test") end)

      v = Repo.one!(from v in Version, where: v.worker_url == "http://w2.test")

      assert v.approval_error ==
               "messaging every owner in Slack failed: ada: channel_not_found; carol: channel_not_found"

      assert log =~ "no owner could be asked"
    end
  end

  test "without the channels scope, approvals show ids and the error names the scope", ctx do
    stub_slack(%{
      "conversations.list" => %{
        ok: false,
        error: "missing_scope",
        needed: "channels:read",
        provided: "chat:write"
      }
    })

    log = capture_log(fn -> register(ctx) end)
    assert log =~ "lacks the channels:read scope"

    assert_received {:slack, "chat.postMessage", %{"text" => text}}
    assert text =~ "• Slack: post in C0123456\n"

    assert {:error, message} = Slack.Channels.list(ctx.scope)
    assert message =~ "lacks the channels:read scope"
    assert message =~ "bree slack app update"
    assert message =~ "bree slack connect"
  end

  describe "the API" do
    setup ctx do
      repo = Bree.Fixtures.github!(ctx.org, ctx.ada)

      Repo.insert!(%Bree.Extensions.Host{
        org_id: ctx.org.id,
        repository_id: repo.id,
        environment: "extensions",
        status: "deployed"
      })

      api =
        build_conn()
        |> put_req_header(
          "authorization",
          "Bearer " <> Bree.Fixtures.token!(ctx.ada_user, ~w(read write setup))
        )
        |> put_req_header("bree-org", "acme")

      %{api: api}
    end

    test "shows a pending version's new permissions with channel names, and who was asked",
         ctx do
      register(ctx)
      body = ctx.api |> get("/api/v0/extensions/review-loop") |> json_response(200)
      assert [v] = body["extension"]["versions"]
      assert v["approval"]["asked"] == ["ada", "carol"]
      assert v["approval"]["error"] == nil

      assert %{"area" => "Slack", "detail" => "post in #pr-reviews (C0123456)"} in v[
               "permissions"
             ]

      assert %{"area" => "GitHub", "detail" => "read code"} in v["approval"]["new"]

      body = ctx.api |> get("/api/v0/extension-hosting") |> json_response(200)

      assert [%{"extension" => "review-loop", "asked" => ["ada", "carol"], "error" => nil}] =
               body["hosting"]["waiting"]
    end

    test "a version is an approval: owners decide it through /approvals with the setup scope",
         ctx do
      v = register(ctx)
      a = approval(v)

      assert %{
               "approvals" => [
                 %{"id" => id, "kind" => "extension_version", "options" => ["approve"]}
               ]
             } =
               ctx.api |> get("/api/v0/approvals") |> json_response(200)

      assert id == a.id

      write_only =
        build_conn()
        |> put_req_header(
          "authorization",
          "Bearer " <> Bree.Fixtures.token!(ctx.ada_user, ~w(read write))
        )
        |> put_req_header("bree-org", "acme")

      assert %{"error" => "insufficient_scope"} =
               write_only |> post("/api/v0/approvals/#{a.id}/approve") |> json_response(403)

      assert %{"approval" => %{"status" => "approved", "decided_by" => "Ada"}} =
               ctx.api |> post("/api/v0/approvals/#{a.id}/approve") |> json_response(200)

      assert Repo.get!(Version, v.id).status == "active"
    end

    test "says why nobody was asked", ctx do
      Repo.update!(Ecto.Changeset.change(ctx.connection, status: "revoked"))
      capture_log(fn -> register(ctx) end)

      body = ctx.api |> get("/api/v0/extension-hosting") |> json_response(200)

      assert [%{"asked" => [], "error" => "Slack isn't connected" <> _}] =
               body["hosting"]["waiting"]

      body = ctx.api |> get("/api/v0/extensions/review-loop") |> json_response(200)

      assert [%{"approval" => %{"error" => "Slack isn't connected" <> _}}] =
               body["extension"]["versions"]
    end
  end
end
