defmodule Bree.SlackTest do
  use Bree.DataCase, async: false

  import Mox
  import Ecto.Query
  alias Bree.{InstanceSecrets, People, Repo, Scope, Slack}
  alias Bree.Slack.{Connection, Events, Message, Post, Text, Thread, ThreadServer}

  setup :set_mox_global

  @team "T0TEAM"
  @bot "UBREE"

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
    Req.Test.set_req_test_to_shared()
    start_supervised!(Bree.FakeRunner)
    previous = Application.get_env(:bree, Bree.Runner)
    Application.put_env(:bree, Bree.Runner, impl: Bree.FakeRunner)
    Application.put_env(:bree, :public_url, "https://bree.test")

    on_exit(fn ->
      Application.put_env(:bree, Bree.Runner, previous)
      Application.delete_env(:bree, :public_url)
    end)

    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)
    stub(Bree.SubstrateMock, :put_egress_policy, fn _, _, _ -> {:ok, %{}} end)
    stub(Bree.SubstrateMock, :delete_actor, fn _, name -> {:ok, %{name: name}} end)
    test = self()

    stub(Bree.SubstrateMock, :suspend_actor, fn _, name, :async ->
      send(test, {:suspended, name})
      {:ok, %{}}
    end)

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {ada_user, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    {_bob_user, bob} = Bree.Fixtures.member!(org, "bob")
    Repo.put_org(org.id)

    Repo.insert!(%Bree.Runtimes.Runtime{
      org_id: org.id,
      status: "ready",
      template: "sandbox-test",
      spec_digest: "test"
    })

    scope = Scope.new(org, ada)
    {:ok, _} = Bree.Secrets.put(scope, "anthropic", "anthropic_oauth_token", "sk-ant-oat-test")

    Repo.system(fn ->
      Repo.insert!(%Slack.App{
        app_id: "A1",
        client_id: "1.2",
        name: "Bree",
        created_by_id: ada_user.id
      })
    end)

    InstanceSecrets.put("slack.client_secret", "client-secret", nil)
    InstanceSecrets.put("slack.signing_secret", "signing-secret", nil)

    stub_slack()
    {:ok, connection} = Slack.install(scope, "code", "https://bree.test/slack/installed")
    assert_received {:slack, "oauth.v2.access", %{"code" => "code"}}

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Bree.Slack.ThreadSupervisor),
          do: DynamicSupervisor.terminate_child(Bree.Slack.ThreadSupervisor, pid)
    end)

    {:ok, _} =
      People.link_identity(ada_user.id, %{
        provider: "slack:" <> @team,
        subject: "UADA",
        login: "ada"
      })

    %{org: org, ada: ada, bob: bob, scope: scope, connection: connection}
  end

  # Slack's Web API: every call is reported to the test, and answered.
  defp stub_slack(answers \\ %{}) do
    test = self()

    Req.Test.stub(Slack.API, fn conn ->
      method = conn.request_path |> String.split("/") |> List.last()
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      params =
        if String.starts_with?(body, "{"), do: Jason.decode!(body), else: URI.decode_query(body)

      send(test, {:slack, method, params})

      answer =
        Map.get_lazy(answers, method, fn ->
          case method do
            "oauth.v2.access" ->
              %{
                ok: true,
                access_token: "xoxb-1",
                refresh_token: "xoxe-1",
                expires_in: 43_200,
                bot_user_id: @bot,
                app_id: "A1",
                team: %{id: @team, name: "Acme Slack"},
                is_enterprise_install: false
              }

            "users.info" ->
              %{ok: true, user: %{name: "someone", profile: %{display_name: "Ada L"}}}

            m when m in ["chat.postMessage", "chat.startStream"] ->
              %{ok: true, ts: "999.#{System.unique_integer([:positive])}"}

            _ ->
              %{ok: true}
          end
        end)

      Req.Test.json(conn, answer)
    end)
  end

  defp event(event, id \\ nil) do
    Jason.encode!(%{
      type: "event_callback",
      team_id: @team,
      event_id: id || "Ev#{System.unique_integer([:positive])}",
      event: event
    })
  end

  defp mention(user, ts, text, extra \\ %{}) do
    Map.merge(
      %{
        "type" => "app_mention",
        "user" => user,
        "text" => "<@#{@bot}> " <> text,
        "ts" => ts,
        "channel" => "C1",
        "team" => @team
      },
      extra
    )
  end

  defp said(user, ts, text, thread_ts) do
    %{
      "type" => "message",
      "channel_type" => "channel",
      "user" => user,
      "text" => text,
      "ts" => ts,
      "thread_ts" => thread_ts,
      "channel" => "C1",
      "team" => @team
    }
  end

  # Front agents go quiet before the test ends, so nothing outlives its database.
  defp settle do
    assert_receive({:suspended, _}, 5_000)
    stopped(200)
  end

  # A server gives its agent up as it stops.
  defp stopped(tries) do
    cond do
      DynamicSupervisor.which_children(Bree.Agents.ServerSupervisor) == [] -> :ok
      tries == 0 -> flunk("an agent's server is still running")
      true -> Process.sleep(10) && stopped(tries - 1)
    end
  end

  defp drain_status do
    receive do
      {:slack, "assistant.threads.setStatus", _} -> drain_status()
    after
      0 -> :ok
    end
  end

  # The reply's full text, whether posted at once or streamed.
  defp reply(timeout \\ 5_000) do
    receive do
      {:slack, "chat.postMessage", %{"markdown_text" => text}} ->
        text

      {:slack, "chat.startStream", %{"markdown_text" => start}} ->
        stream_rest(start, timeout)
    after
      timeout -> flunk("no reply was posted")
    end
  end

  defp stream_rest(acc, timeout) do
    receive do
      {:slack, "chat.appendStream", %{"markdown_text" => t}} -> stream_rest(acc <> t, timeout)
      {:slack, "chat.stopStream", p} -> acc <> (p["markdown_text"] || "")
    after
      timeout -> flunk("the stream never stopped")
    end
  end

  test "installing connects a workspace to one organization, and only an owner can", ctx do
    assert %Connection{team_id: @team, team_name: "Acme Slack", status: "active"} = ctx.connection
    assert {:ok, "xoxb-1"} = Slack.bot_token(ctx.connection)
    assert {:error, :not_an_owner} = Slack.install(Scope.new(ctx.org, ctx.bob), "code", "x")

    {:ok, other} =
      Bree.Fixtures.create_organization(%{name: "Other", slug: "other", atespace: "other"})

    {_, carol} = Bree.Fixtures.member!(other, "carol", "owner")

    assert {:error, :connected_elsewhere} =
             Repo.with_org(other.id, fn -> Slack.install(Scope.new(other, carol), "code", "x") end)
  end

  test "a copy of the connection from before a refresh doesn't refresh again", ctx do
    stale =
      ctx.connection
      |> Ecto.Changeset.change(bot_token_expires_at: DateTime.add(DateTime.utc_now(), 60))
      |> Repo.update!()

    stub_slack(%{
      "oauth.v2.access" => %{
        ok: true,
        access_token: "xoxb-2",
        refresh_token: "xoxe-2",
        expires_in: 43_200
      }
    })

    assert {:ok, "xoxb-2"} = Slack.bot_token(stale)
    assert_received {:slack, "oauth.v2.access", %{"refresh_token" => "xoxe-1"}}

    stub_slack(%{"oauth.v2.access" => %{ok: false, error: "invalid_refresh_token"}})
    assert {:ok, "xoxb-2"} = Slack.bot_token(stale)
    refute_received {:slack, "oauth.v2.access", _}
    assert Slack.connection_for_team(@team)

    expired =
      Repo.reload!(stale)
      |> Ecto.Changeset.change(bot_token_expires_at: DateTime.utc_now())
      |> Repo.update!()

    assert {:error, "the Slack workspace's token was revoked"} = Slack.bot_token(expired)
    refute Slack.connection_for_team(@team)
  end

  test "a mention starts a conversation in its thread, and only mentions reach Bree", _ctx do
    first = mention("UADA", "100.1", "what's up?")

    # Slack sends a channel mention as two events; it's taken in once.
    assert :ok = Events.receive(event(first))

    assert :ok =
             Events.receive(
               event(Map.merge(first, %{"type" => "message", "channel_type" => "channel"}))
             )

    # A mention that starts a thread shows 👀 in the channel until the reply starts.
    assert_receive {:slack, "reactions.add",
                    %{"channel" => "C1", "timestamp" => "100.1", "name" => "eyes"}},
                   5_000

    assert_receive {:slack, "assistant.threads.setStatus", %{"thread_ts" => "100.1"}}, 5_000
    assert reply() == "echo: From Ada:\n\n@Bree what's up?"

    assert_receive {:slack, "reactions.remove",
                    %{"channel" => "C1", "timestamp" => "100.1", "name" => "eyes"}},
                   5_000

    refute_received {:slack, "reactions.add", _}
    drain_status()

    assert [%Message{status: "routed", event: nil}] = Repo.all(Message)
    thread = Repo.one!(Thread)
    assert %{channel: "C1", thread_ts: "100.1", channel_type: "channel"} = thread
    assert [%Post{kind: "reply", status: "posted"}] = Repo.all(Post)

    # Nothing else is recorded or reaches it, in its thread or anywhere else.
    Events.receive(event(said("UADA", "100.2", "Bob, can you look?", "100.1")))
    Events.receive(event(said("UADA", "200.1", "lunch?", nil)))
    refute_receive {:slack, "assistant.threads.setStatus", _}, 300
    assert Repo.aggregate(Message, :count) == 1
    settle()

    # In a DM with Bree alone every message is for Bree; a group DM needs a mention.
    dm = %{"channel" => "D1", "channel_type" => "im"}
    Events.receive(event(Map.merge(said("UADA", "300.1", "hello", nil), dm)))
    assert reply() == "echo: From Ada:\n\nhello"
    settle()

    group = %{"channel" => "G1", "channel_type" => "mpim"}
    Events.receive(event(Map.merge(said("UADA", "300.2", "hello all", nil), group)))
    refute_receive {:slack, "assistant.threads.setStatus", %{"channel_id" => "G1"}}, 300
    assert Repo.aggregate(Message, :count) == 2
  end

  describe "after a thread's server stopped" do
    setup do
      stub_slack(%{"conversations.replies" => %{ok: true, messages: []}})
      :ok
    end

    defp server(ctx, thread_ts) do
      [{pid, _}] = Registry.lookup(Bree.Slack.Registry, {ctx.connection.id, "C1", thread_ts})
      pid
    end

    defp chunk_event(run, seq, text) do
      Repo.insert!(%Bree.Agents.Event{
        org_id: run.org_id,
        agent_id: run.agent_id,
        run_id: run.id,
        seq: seq,
        type: "acp",
        payload: %{
          "type" => "acp",
          "from" => "agent",
          "message" => %{
            "method" => "session/update",
            "params" => %{
              "update" => %{
                "sessionUpdate" => "agent_message_chunk",
                "messageId" => "m-#{seq}",
                "content" => %{"type" => "text", "text" => text}
              }
            }
          }
        }
      })
    end

    test "a reply's stream is carried on in the same message", ctx do
      Events.receive(event(mention("UADA", "500.1", "think aloud")))
      assert_receive {:slack, "chat.startStream", %{"markdown_text" => "Thinking."}}, 5_000
      # The stub answers before the server has kept the answer.
      _ = :sys.get_state(server(ctx, "500.1"))
      assert %Post{status: "streaming", ts: ts, sent: 9} = Repo.one!(Post)

      old = server(ctx, "500.1")
      ref = Process.monitor(old)
      Process.exit(old, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old, _}

      Events.receive(event(mention("UADA", "500.2", "go on", %{"thread_ts" => "500.1"})))
      assert stream_rest("", 5_000) =~ "steered: From Ada"
      refute_received {:slack, "chat.startStream", _}
      refute_received {:slack, "chat.postMessage", _}
      _ = :sys.get_state(server(ctx, "500.1"))
      assert %Post{status: "posted", ts: ^ts} = Repo.one!(Post)
      settle()
    end

    @tag :capture_log
    test "what the agent wrote is read from its log, whichever entries were announced", ctx do
      Events.receive(event(mention("UADA", "600.1", "think aloud")))
      assert_receive {:slack, "chat.startStream", %{"markdown_text" => "Thinking."}}, 5_000
      _ = :sys.get_state(server(ctx, "600.1"))

      run = Repo.one!(from r in Bree.Agents.Run, where: r.status == "running")
      cursor = Bree.Agents.cursor(run.agent_id)
      chunk_event(run, cursor + 1001, "Missed.")
      chunk_event(run, cursor + 1002, "Seen.")
      send(server(ctx, "600.1"), {:event, cursor + 1002, run.id})

      assert_receive {:slack, "chat.appendStream", %{"markdown_text" => more}}, 5_000
      assert more == "\n\nMissed.\n\nSeen."

      Events.receive(event(mention("UADA", "600.2", "go on", %{"thread_ts" => "600.1"})))
      assert_receive {:slack, "chat.stopStream", _}, 5_000
      settle()
    end

    test "an owed reply is posted by the sweeper; one that may have reached Slack never again",
         ctx do
      Events.receive(event(mention("UADA", "700.1", "hi")))
      assert reply() =~ "hi"
      settle()

      thread = Repo.one!(Thread)
      front = Slack.Threads.front_agent(thread)
      now = DateTime.utc_now()

      [owed, claimed] =
        for {status, n} <- [{"pending", 1}, {"posting", 2}] do
          run =
            Repo.insert!(%Bree.Agents.Run{
              org_id: front.org_id,
              agent_id: front.id,
              status: "completed",
              started_at: now,
              ended_at: now
            })

          chunk_event(run, front.event_cursor + 1000 + n, "Reply #{n}.")

          Repo.insert!(%Post{
            org_id: thread.org_id,
            thread_id: thread.id,
            kind: "reply",
            subject_id: run.id,
            status: status
          })
        end

      # A fresh claim may still be on its way to Slack.
      Slack.Sweeper.sweep(0)
      assert_receive {:slack, "chat.postMessage", %{"markdown_text" => "Reply 1."}}, 5_000
      _ = :sys.get_state(server(ctx, "700.1"))
      assert %Post{status: "posted"} = Repo.reload!(owed)
      assert %Post{status: "posting"} = Repo.reload!(claimed)

      Repo.update_all(from(p in Post, where: p.id == ^claimed.id),
        set: [updated_at: DateTime.add(now, -120)]
      )

      log =
        ExUnit.CaptureLog.capture_log([metadata: [:run_id, :slack_post]], fn ->
          Slack.Sweeper.sweep(0)
          _ = :sys.get_state(server(ctx, "700.1"))
        end)

      assert log =~ "it won't be posted again"
      assert log =~ "run_id=#{claimed.subject_id}"
      assert log =~ "slack_post=#{claimed.id}"
      refute_received {:slack, "chat.postMessage", _}
      assert %Post{status: "abandoned", ts: nil} = Repo.reload!(claimed)
      assert Slack.Threads.unposted(0) == []
    end

    @tag :capture_log
    test "a message whose take-in failed halfway is said once when it's tried again", ctx do
      Events.receive(event(mention("UADA", "800.1", "hello")))
      assert reply() =~ "hello"
      settle()

      for sql <- [
            "CREATE SEQUENCE failing_routes",
            """
            CREATE FUNCTION fail_first_route() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
              IF nextval('failing_routes') = 1 THEN RAISE EXCEPTION 'not routed yet'; END IF;
              RETURN NEW;
            END $$
            """,
            """
            CREATE TRIGGER fail_first_route BEFORE UPDATE ON slack_messages
              FOR EACH ROW WHEN (NEW.status = 'routed') EXECUTE FUNCTION fail_first_route()
            """
          ],
          do: Bree.Repo.Postgres.query!(sql)

      Events.receive(event(mention("UADA", "800.2", "once only", %{"thread_ts" => "800.1"})))
      _ = :sys.get_state(server(ctx, "800.1"))
      row = Repo.get_by!(Message, ts: "800.2")
      assert %Message{status: "received", attempts: 1} = row

      ThreadServer.inbound(ctx.connection, row)
      assert reply() =~ "once only"
      settle()

      assert %Message{status: "routed"} = Repo.reload!(row)
      said = from m in Bree.Conversations.Message, where: m.source == "human"
      assert Repo.aggregate(said, :count) == 2
    end
  end

  describe "a thread's owner (ADR 0028)" do
    defp instance(age_s) do
      id = Ecto.UUID.generate()

      Bree.Repo.Postgres.query!(
        """
        INSERT INTO core_instances (id, node, version, started_at, heartbeat_at)
        VALUES ($1, 'other@host', '0', now(), now() - make_interval(secs => $2))
        """,
        [Ecto.UUID.dump!(id), age_s]
      )

      id
    end

    defp give_thread(ctx, thread_ts, instance_id) do
      Repo.query!(
        """
        INSERT INTO coordinator_claims AS c (kind, key, org_id, instance_id, epoch, inserted_at, updated_at)
        VALUES ('slack_thread', $1, $2, $3, nextval('coordinator_epochs'), now(), now())
        ON CONFLICT (kind, key) DO UPDATE SET instance_id = EXCLUDED.instance_id, epoch = EXCLUDED.epoch
        RETURNING epoch
        """,
        [
          "#{ctx.connection.id}/C1/#{thread_ts}",
          Ecto.UUID.dump!(ctx.org.id),
          Ecto.UUID.dump!(instance_id)
        ]
      ).rows
      |> hd()
      |> hd()
    end

    test "a thread another live instance owns is its to handle; one whose owner is gone is taken",
         ctx do
      give_thread(ctx, "950.1", instance(1))
      Phoenix.PubSub.subscribe(Bree.PubSub, "slack-thread:#{ctx.connection.id}/C1/950.1")

      Events.receive(event(mention("UADA", "950.1", "who has this?")))
      assert_receive {:told, {:inbound, _}}
      assert Registry.lookup(Bree.Slack.Registry, {ctx.connection.id, "C1", "950.1"}) == []
      assert %Message{status: "received", attempts: 0} = Repo.one!(Message)

      give_thread(ctx, "950.1", instance(60))
      Slack.Sweeper.sweep(0)
      assert reply() =~ "who has this?"
      settle()
    end

    test "a server handed a thread waits until the claim is its own, then handles what it was told",
         ctx do
      owner = instance(1)

      held = %Bree.Claims.Claim{
        kind: "slack_thread",
        key: "#{ctx.connection.id}/C1/980.1",
        org_id: ctx.org.id,
        instance_id: owner,
        epoch: give_thread(ctx, "980.1", owner)
      }

      key = {ctx.org.id, ctx.connection.id, "C1", "980.1"}
      assert :cold = ThreadServer.adopt(key, %{"v" => 99})
      assert :ok = ThreadServer.adopt(key, %{"v" => 1, "names" => %{}, "runs" => []})

      Events.receive(event(mention("UADA", "980.1", "are you there?")))
      _ = :sys.get_state(server(ctx, "980.1"))
      refute_received {:slack, _, _}
      assert %Message{status: "received", attempts: 0} = Repo.one!(Message)

      {:ok, epoch} = Bree.Claims.transfer(held, Bree.Instance.id())
      assert :ok = ThreadServer.activate(key, epoch)
      assert reply() =~ "are you there?"
      settle()
    end

    test "a thread's server finds what it was never told about", ctx do
      stub_slack(%{"conversations.replies" => %{ok: true, messages: []}})
      Events.receive(event(mention("UADA", "970.1", "hi")))
      assert reply() =~ "hi"
      settle()

      # Recorded on another node, whose word never arrived.
      Repo.insert!(%Message{
        org_id: ctx.org.id,
        connection_id: ctx.connection.id,
        channel: "C1",
        ts: "970.2",
        thread_ts: "970.1",
        slack_user: "UADA",
        status: "received",
        event: mention("UADA", "970.2", "anyone?", %{"thread_ts" => "970.1"}),
        updated_at: DateTime.add(DateTime.utc_now(), -60)
      })

      send(server(ctx, "970.1"), :recheck)
      assert reply() =~ "anyone?"
      settle()
    end

    @tag :capture_log
    test "a server whose thread was taken over posts nothing more", ctx do
      Events.receive(event(mention("UADA", "960.1", "hi")))
      assert reply() =~ "hi"
      settle()
      server = server(ctx, "960.1")
      ref = Process.monitor(server)
      thread = Repo.one!(Thread)
      front = Slack.Threads.front_agent(thread)
      now = DateTime.utc_now()

      run =
        Repo.insert!(%Bree.Agents.Run{
          org_id: front.org_id,
          agent_id: front.id,
          status: "completed",
          started_at: now,
          ended_at: now
        })

      chunk_event(run, front.event_cursor + 1001, "Not from the old owner.")
      give_thread(ctx, "960.1", instance(1))

      GenServer.cast(server, {:run_ended, run.id})
      assert_receive {:DOWN, ^ref, :process, ^server, _}, 2_000
      refute_received {:slack, "chat.postMessage", %{"markdown_text" => "Not from" <> _}}
      assert Repo.all(from p in Post, where: p.subject_id == ^run.id) == []
      Process.sleep(100)
      assert Registry.lookup(Bree.Slack.Registry, {ctx.connection.id, "C1", "960.1"}) == []
    end
  end

  test "a message that never reaches the agent gets a reply saying why, once", _ctx do
    stub(Bree.SubstrateMock, :create_actor, fn _, _, _ ->
      {:error, Bree.Substrate.Error.new(:unauthenticated, "invalid bearer token")}
    end)

    Events.receive(event(mention("UADA", "400.1", "what repos do I have?")))

    assert_receive {:slack, "assistant.threads.setStatus", %{"thread_ts" => "400.1"}}, 5_000

    assert reply() =~
             "problem on my side: the agent's sandbox could not be set up: invalid bearer token"

    assert_receive {:slack, "reactions.remove", %{"timestamp" => "400.1", "name" => "eyes"}},
                   5_000

    assert_receive {:slack, "reactions.add", %{"timestamp" => "400.1", "name" => "warning"}},
                   5_000

    assert [%Post{kind: "failure", status: "posted"}] = Repo.all(Post)

    # Once the cause is fixed, the next mention sets the sandbox up again.
    config = Application.get_env(:bree, Bree.Agents.Server)

    Application.put_env(
      :bree,
      Bree.Agents.Server,
      Keyword.put(config, :provision_retry_after_ms, 0)
    )

    on_exit(fn -> Application.put_env(:bree, Bree.Agents.Server, config) end)
    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)

    stub_slack(%{"conversations.replies" => %{ok: true, messages: []}})
    Events.receive(event(mention("UADA", "400.2", "try again?", %{"thread_ts" => "400.1"})))
    assert reply() =~ "try again?"
    refute_received {:slack, "reactions.add", %{"name" => "eyes", "timestamp" => "400.2"}}
    settle()
  end

  describe "what an owner must fix is said plainly" do
    test "a runtime that failed to set up", _ctx do
      Repo.update_all(Bree.Runtimes.Runtime,
        set: [status: "failed", template: nil, error: "no healthy connection available"]
      )

      Events.receive(event(mention("UADA", "410.1", "hello")))

      assert reply() ==
               "I can't work in Acme yet: its runtime failed to set up. An owner can retry with `bree orgs retry`."

      assert_receive {:slack, "reactions.add", %{"timestamp" => "410.1", "name" => "warning"}},
                     5_000

      message = Repo.one!(from m in Bree.Conversations.Message, where: m.status == "failed")
      assert message.error_code == "runtime_failed"
      assert message.error =~ "no healthy connection available"
    end

    test "an organization with no model access", ctx do
      {:ok, _} = Bree.Secrets.remove(ctx.scope, "anthropic")
      Events.receive(event(mention("UADA", "420.1", "hello")))

      assert reply() ==
               "I can't work in Acme yet: it has no model access. An owner adds it with `bree secrets set anthropic`."

      message = Repo.one!(from m in Bree.Conversations.Message, where: m.status == "failed")
      assert message.error_code == "no_model_access"
    end
  end

  test "the thread shows Bree at work until it answers, why it's slow, and a long wait gets a message once",
       _ctx do
    config = Application.get_env(:bree, ThreadServer, [])
    Application.put_env(:bree, ThreadServer, Keyword.put(config, :still_waiting_ms, 1_000))
    agents = Application.get_env(:bree, Bree.Agents.Server)

    Application.put_env(
      :bree,
      Bree.Agents.Server,
      Keyword.put(agents, :provision_wait_ms, 30_000)
    )

    on_exit(fn ->
      Application.put_env(:bree, ThreadServer, config)
      Application.put_env(:bree, Bree.Agents.Server, agents)
    end)

    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ ->
      Process.sleep(300)
      {:ok, %{name: name}}
    end)

    Events.receive(event(mention("UADA", "450.1", "hello")))

    # The front agent's sandbox is created for the conversation's first message.
    assert_receive {:slack, "assistant.threads.setStatus",
                    %{
                      "status" => "is setting up its workspace…",
                      "channel_id" => "C1",
                      "thread_ts" => "450.1"
                    }},
                   5_000

    assert reply() =~ "hello"
    settle()

    # The sandbox can't be reached for a while.
    test_pid = self()
    handler = "wake-wait-#{inspect(test_pid)}"

    :telemetry.attach(
      handler,
      [:bree, :agent, :wake_wait],
      fn _, measurements, meta, _ -> send(test_pid, {:wake_wait, measurements, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    Bree.FakeRunner.unreachable(2)
    stub_slack(%{"conversations.replies" => %{ok: true, messages: []}})
    Events.receive(event(mention("UADA", "450.2", "again", %{"thread_ts" => "450.1"})))

    assert_receive {:slack, "assistant.threads.setStatus", %{"status" => "is thinking…"}}, 5_000
    assert_receive {:slack, "assistant.threads.setStatus", %{"status" => "is waking up…"}}, 5_000

    assert_receive {:slack, "chat.postMessage",
                    %{"markdown_text" => "Still on it: my workspace is waking up." <> _}},
                   5_000

    assert reply(10_000) =~ "again"
    assert [%Post{status: "posted"}] = Repo.all(from p in Post, where: p.kind == "waiting")

    assert_receive {:wake_wait, %{duration_ms: ms},
                    %{reason: :waking, kind: "front", outcome: "woke"}},
                   5_000

    assert ms >= 2_000
    settle()
  end

  test "Bree sends a direct message to someone named by @name or member id", %{scope: scope} do
    members = [
      %{id: "UCAROL", name: "carol", profile: %{display_name: "Carol W"}},
      %{id: "UBOT", name: "carol", is_bot: true, profile: %{}},
      %{id: "UOLD", name: "carol.w", deleted: true, profile: %{display_name: "Carol W"}},
      %{id: "UDAN", name: "dan", profile: %{display_name: "Carol W"}}
    ]

    stub_slack(%{
      "users.list" => %{ok: true, members: members, response_metadata: %{next_cursor: ""}}
    })

    assert {:ok, %{user: "UCAROL"}} = Slack.direct_message(scope, "@Carol", "hello")
    assert_receive {:slack, "chat.postMessage", %{"channel" => "UCAROL", "text" => "hello"}}

    assert {:ok, %{user: "UDAN"}} = Slack.direct_message(scope, "UDAN", "hi")

    assert {:error, "several people in Acme Slack go by @carol w" <> _} =
             Slack.direct_message(scope, "@carol w", "x")

    assert {:error, "nobody in Acme Slack goes by @erin"} =
             Slack.direct_message(scope, "@erin", "x")

    assert {:error, "name them as @name or by member id, not carol"} =
             Slack.direct_message(scope, "carol", "x")

    refute_received {:slack, "chat.postMessage", %{"text" => "x"}}
  end

  test "a mention gets the profile set for its channel", ctx do
    attrs = %{"display_name" => "Sam", "instructions" => "Help."}
    {:ok, version} = Bree.Profiles.publish(ctx.scope, "support", nil, attrs)
    {:ok, _} = Bree.Profiles.activate(ctx.scope, "support", nil, 1)
    {:ok, _} = Bree.Profiles.put_channel(ctx.scope, "C1", "support")
    Bree.FakeRunner.features(["system_prompt_mode"])

    assert :ok = Events.receive(event(mention("UADA", "100.1", "what's up?")))
    assert reply() =~ "echo: From Ada:"
    assert_receive {:slack, "reactions.remove", _}, 5_000
    assert_receive {:suspended, _}, 5_000

    thread = Repo.one!(Thread)

    assert %{profile_version_id: id} =
             Repo.get_by!(Bree.Agents.Agent, conversation_id: thread.conversation_id)

    assert id == version.id
    drain_status()
  end

  test "each mention catches up on the thread since Bree last took a message in", _ctx do
    thread = [
      %{"user" => "UBOB", "ts" => "400.1", "text" => "the build is red again"},
      %{"user" => "UADA", "ts" => "400.2", "text" => "<@#{@bot}> can you check?"},
      %{"user" => @bot, "ts" => "400.3", "text" => "On it."},
      %{"user" => "UBOB", "ts" => "400.4", "text" => "it's the flaky test"},
      %{"bot_id" => "B9", "username" => "CI", "ts" => "400.5", "text" => "build #12 passed"},
      %{"user" => "UADA", "ts" => "400.6", "text" => "<@#{@bot}> still red?"}
    ]

    stub_slack(%{"conversations.replies" => %{ok: true, messages: thread}})

    Events.receive(event(mention("UADA", "400.2", "can you check?", %{"thread_ts" => "400.1"})))

    assert_receive {:slack, "conversations.replies", %{"ts" => "400.1", "latest" => "400.2"} = p},
                   5_000

    refute Map.has_key?(p, "oldest")
    first = reply()
    assert first =~ "what was said in this Slack thread before this message"
    assert first =~ "**Ada L:** the build is red again"
    assert first =~ "---\n\nAda:\n\n@Bree can you check?"
    assert %Thread{thread_ts: "400.1", seen_ts: "400.2"} = Repo.one!(Thread)
    settle()

    Events.receive(event(mention("UADA", "400.6", "still red?", %{"thread_ts" => "400.1"})))

    assert_receive {:slack, "conversations.replies", %{"oldest" => "400.2", "latest" => "400.6"}},
                   5_000

    second = reply()
    assert second =~ "since you last read it"
    assert second =~ "it's the flaky test"
    assert second =~ "**CI (an app):** build #12 passed"
    refute second =~ "the build is red again"
    refute second =~ "On it."
    assert %Thread{seen_ts: "400.6"} = Repo.one!(Thread)
    settle()
  end

  test "a long thread's catch-up keeps the latest messages and says what it left out", _ctx do
    chatter =
      for i <- 1..250,
          do: %{"user" => "UBOB", "ts" => "800.#{1000 + i}", "text" => "message #{i}"}

    mention = %{"user" => "UADA", "ts" => "800.2000", "text" => "<@#{@bot}> summary?"}
    stub_slack(%{"conversations.replies" => %{ok: true, messages: chatter ++ [mention]}})

    Events.receive(event(mention("UADA", "800.2000", "summary?", %{"thread_ts" => "800.1001"})))
    text = reply()
    assert text =~ "(50 earlier messages aren't shown.)"
    assert text =~ "message 250"
    refute text =~ "message 50\n"
    settle()
  end

  test "someone who hasn't linked their Slack account is told how, privately and once", _ctx do
    Events.receive(event(mention("UBOB", "500.1", "hi")))

    # A mention that starts no thread is answered in the channel, where it shows.
    assert_receive {:slack, "chat.postEphemeral", %{"user" => "UBOB", "text" => text} = p},
                   5_000

    refute Map.has_key?(p, "thread_ts")
    assert text =~ "https://bree.test/slack/link?team=#{@team}"

    Events.receive(event(said("UBOB", "500.2", "<@#{@bot}> hello?", "500.1")))
    refute_receive {:slack, "chat.postEphemeral", _}, 500

    # In someone else's thread, the notice goes in that thread.
    Events.receive(event(said("UCAROL", "510.2", "<@#{@bot}> me too", "510.1")))

    assert_receive {:slack, "chat.postEphemeral", %{"user" => "UCAROL", "thread_ts" => "510.1"}},
                   5_000

    assert Repo.aggregate(Thread, :count) == 0
    assert ["unlinked", "unlinked", "unlinked"] = Repo.all(from m in Message, select: m.status)
  end

  test "an edit that adds a mention counts as one; a delete removes the text", _ctx do
    Events.receive(
      event(%{
        "type" => "message",
        "subtype" => "message_changed",
        "channel" => "C1",
        "channel_type" => "channel",
        "message" => %{"user" => "UADA", "ts" => "600.1", "text" => "<@#{@bot}> now?"},
        "previous_message" => %{"user" => "UADA", "ts" => "600.1", "text" => "now?"}
      })
    )

    assert reply() =~ "@Bree now?"

    Events.receive(
      event(%{
        "type" => "message",
        "subtype" => "message_deleted",
        "channel" => "C1",
        "deleted_ts" => "600.1"
      })
    )

    assert [%{body: "(deleted in Slack)"}] = Repo.all(Bree.Conversations.Message)
    assert [%Message{status: "deleted"}] = Repo.all(Message)
    settle()
  end

  test "events from a workspace no organization connected are refused" do
    Repo.system(fn -> Repo.update_all(Connection, set: [team_id: "T0OTHER"]) end)
    assert :ok = Events.receive(event(mention("UADA", "700.1", "hi")))
    refute_receive {:slack, _, _}, 300
    assert Repo.system(fn -> Repo.aggregate(Message, :count) end) == 0
  end

  test "an uninstall revokes the connection", ctx do
    Events.receive(event(%{"type" => "app_uninstalled"}))
    assert %Connection{status: "revoked"} = Repo.reload(ctx.connection)
    assert Slack.connection_for_team(@team) == nil
  end

  test "a deactivated Slack user loses their link", ctx do
    Events.receive(
      event(%{"type" => "user_change", "user" => %{"id" => "UADA", "deleted" => true}})
    )

    assert Slack.principal_for(ctx.connection, "UADA") == :unlinked
  end

  test "Slack's signature is checked over the timestamp and body" do
    body = ~s({"type":"url_verification","challenge":"c"})
    ts = Integer.to_string(System.os_time(:second))

    sig =
      "v0=" <>
        Base.encode16(:crypto.mac(:hmac, :sha256, "signing-secret", "v0:#{ts}:" <> body),
          case: :lower
        )

    assert :ok =
             Events.verify([{"x-slack-request-timestamp", ts}, {"x-slack-signature", sig}], body)

    assert {:error, :bad_signature} =
             Events.verify(
               [{"x-slack-request-timestamp", ts}, {"x-slack-signature", sig}],
               body <> " "
             )

    old = Integer.to_string(System.os_time(:second) - 600)

    assert {:error, :stale} =
             Events.verify([{"x-slack-request-timestamp", old}, {"x-slack-signature", sig}], body)

    assert {:error, :unsigned} = Events.verify([], body)
    assert {:challenge, "c"} = Events.receive(body)
  end

  test "text: Slack markup in, safe Markdown out" do
    assert Text.inbound("<@U1> see <https://x.io|the doc> &amp; <#C9|ops> <!here>", fn
             "U1" -> "Ada"
           end) == "@Ada see the doc (https://x.io) & #ops @here"

    out = Text.outbound("ping <!channel> and @here, mail ben@here.com")
    refute out =~ "<!channel>"
    refute out =~ ~r/(?<!\w)@here\b/
    assert out =~ "ben@here.com"

    long = Text.outbound("```\n" <> String.duplicate("a", 20_000))
    assert byte_size(long) < 12_000
    assert long =~ "```\n\n_(cut short"
  end

  test "a button press is owed once, and checked for the person who pressed it" do
    press = fn user, task_id, at ->
      payload = %{
        type: "block_actions",
        team: %{id: @team},
        user: %{id: user},
        channel: %{id: "C1"},
        message: %{thread_ts: "900.1"},
        response_url: "https://hooks.slack.com/actions/T/1/x",
        actions: [%{action_id: "task_stop", value: task_id, action_ts: at}]
      }

      assert :ok =
               Bree.Slack.Interactions.receive(URI.encode_query(payload: Jason.encode!(payload)))
    end

    gone = Ecto.UUID.generate()
    press.("UBOB", gone, "1.1")
    press.("UBOB", gone, "1.1")
    press.("UADA", gone, "1.2")

    jobs = Repo.system(fn -> Repo.all(Oban.Job) end)
    assert length(jobs) == 2
    refute Enum.any?(jobs, &(inspect(&1.args) =~ "hooks.slack.com"))

    Bree.TestJobs.drain()

    assert_received {:slack, "chat.postEphemeral",
                     %{
                       "user" => "UBOB",
                       "channel" => "C1",
                       "thread_ts" => "900.1",
                       "text" => "Link your Slack account" <> _
                     }}

    assert_received {:slack, "chat.postEphemeral",
                     %{"user" => "UADA", "text" => "That task is gone."}}
  end

  test "a task's card shows its build's progress, then its workspace setting up, edited in place",
       ctx do
    config = Application.get_env(:bree, ThreadServer, [])
    Application.put_env(:bree, ThreadServer, Keyword.put(config, :card_ms, 300))
    on_exit(fn -> Application.put_env(:bree, ThreadServer, config) end)

    Events.receive(event(mention("UADA", "990.1", "build the demo")))
    assert reply() =~ "build the demo"
    settle()

    thread = Repo.one!(Thread)
    repo = Bree.Fixtures.github!(ctx.org, ctx.ada)

    build =
      Repo.insert!(%Bree.Builds.Build{
        org_id: ctx.org.id,
        repository_id: repo.id,
        environment: "demo",
        principal_id: ctx.ada.id,
        tree: String.duplicate("b", 64),
        ref: "refs/heads/main",
        commit: String.duplicate("c", 40),
        digest: "d-demo",
        status: "building"
      })

    agent = Bree.Agents.create_agent!(ctx.org, nil, "task")

    task =
      Repo.insert!(%Bree.Tasks.Task{
        org_id: ctx.org.id,
        conversation_id: thread.conversation_id,
        agent_id: agent.id,
        requested_by_id: ctx.ada.id,
        repository_id: repo.id,
        environment: "demo",
        build_id: build.id,
        ref: "refs/heads/main",
        commit: String.duplicate("c", 40),
        title: "Seed it",
        intent: "seed the database",
        status: "working"
      })

    card = fn method ->
      assert_receive {:slack, ^method, %{"blocks" => blocks}}, 5_000
      blocks |> Jason.decode!() |> hd() |> get_in(["text", "text"])
    end

    Slack.Threads.task_changed(task)
    text = card.("chat.postMessage")
    assert text =~ "Building the `demo` environment: starting"
    assert text =~ "`bree builds follow #{build.id}`"
    assert text =~ "`bree tasks show #{task.id}`"

    # Steps come faster than the card is edited: one edit shows where the build is.
    for {step, status} <- [{"postgres", "running"}, {"postgres", "done"}, {"seed", "running"}] do
      Bree.Builds.put_step(build, step, %{"status" => status})

      Bree.Builds.broadcast(build.id, %{"event" => "step", "step" => step, "status" => status})
    end

    assert card.("chat.update") =~ "Building the `demo` environment: `seed` (1 step done)"
    refute_receive {:slack, "chat.update", _}, 500

    {:ok, _} = Bree.Builds.mark_ready(build, template: "env-demo", warm_tag: "warm-demo")
    Bree.Builds.broadcast(build.id, %{event: "ready"})
    text = card.("chat.update")
    assert text =~ "Setting up the workspace"
    refute text =~ "bree builds follow"

    agent = Bree.Agents.update_agent!(agent, status: "ready")
    Bree.Tasks.provisioned(agent)
    assert card.("chat.update") =~ "Working"
    assert Repo.aggregate(from(p in Post, where: p.kind == "task"), :count) == 1
  end

  test "a task's status message has buttons only while they mean something" do
    task = %Bree.Tasks.Task{id: "t1", title: "Fix <it>", status: "working", branch: "main"}
    repo = %Bree.Git.Repository{path: "acme/api"}
    {_, [section, actions]} = ThreadServer.task_message(task, repo)
    assert section.text.text =~ "*Task: Fix &lt;it&gt;*"
    assert section.text.text =~ "`bree tasks show t1`"
    assert Enum.map(actions.elements, & &1.action_id) == ["task_stop", "task_cancel"]
    assert {_, [_]} = ThreadServer.task_message(%{task | status: "cancelled"}, repo)
  end
end
