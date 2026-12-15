defmodule Bree.ClusterTest do
  @moduledoc """
  Two core nodes on one database (ADR 0028): the test's node and a peer. The
  test's rows are committed, since the peer has connections of its own, and
  removed when it ends.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import Mox
  alias Bree.{Agents, Claims, Conversations, Repo, Scope, TestCluster}
  alias Bree.Agents.Run
  alias Bree.Conversations.Message

  @moduletag timeout: 120_000
  @moduletag :capture_log
  @slug "cluster-test"
  @delivery "c1a5e7e2-0000-4000-8000-000000000036"

  setup :set_mox_global

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Bree.Repo.Postgres, sandbox: false)
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
    start_supervised!(Bree.FakeRunner)
    previous = Application.get_env(:bree, Bree.Runner)
    Application.put_env(:bree, Bree.Runner, impl: Bree.FakeRunner)
    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)
    stub(Bree.SubstrateMock, :put_egress_policy, fn _, _, _ -> {:ok, %{}} end)
    stub(Bree.SubstrateMock, :suspend_actor, fn _, _, _ -> {:ok, %{}} end)

    clean()

    on_exit(fn ->
      Application.put_env(:bree, Bree.Runner, previous)

      for {_, pid, _, _} <- DynamicSupervisor.which_children(Bree.Agents.ServerSupervisor),
          do: DynamicSupervisor.terminate_child(Bree.Agents.ServerSupervisor, pid)

      clean()
    end)

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Cluster", slug: @slug, atespace: @slug})

    Repo.put_org(org.id)
    {:ok, ada} = Bree.Fixtures.create_principal(org, %{kind: "human", handle: "ada", name: "Ada"})

    Repo.insert!(%Bree.Runtimes.Runtime{
      org_id: org.id,
      status: "ready",
      template: "sandbox-test",
      spec_digest: "test"
    })

    scope = Scope.new(org, ada)
    {:ok, _} = Bree.Secrets.put(scope, "anthropic", "anthropic_oauth_token", "sk-ant-oat-test")
    %{org: org, ada: ada, scope: scope}
  end

  defp cluster(ctx, env \\ [], opts \\ []) do
    {peer, node} = TestCluster.start(env, opts)
    os_pid = to_string(:peer.call(peer, :os, :getpid, []))

    # The peer outlives the test unless it's stopped. Its instance's row goes once it has, or it would write another.
    on_exit(fn ->
      stop(peer)
      gone(os_pid)
      clean()
    end)

    Map.merge(ctx, %{peer: peer, node: node})
  end

  defp stop(peer) do
    :peer.stop(peer)
  catch
    :exit, _ -> :ok
  end

  defp gone(os_pid, tries \\ 200) do
    case System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true) do
      {_, 0} when tries > 0 -> Process.sleep(25) && gone(os_pid, tries - 1)
      _ -> :ok
    end
  end

  # The test's organization and everything of it, and the instances of peers that are gone.
  defp clean do
    {:ok, conn} =
      Bree.Repo.Postgres.config()
      |> Keyword.take(~w(hostname port username password database)a)
      |> Postgrex.start_link()

    Postgrex.query!(conn, "SELECT set_config('bree.system', 'on', false)", [])

    Postgrex.query!(
      conn,
      "DELETE FROM oban_jobs WHERE args->>'org_id' IN (SELECT id::text FROM organizations WHERE slug = $1)",
      [@slug]
    )

    Postgrex.query!(conn, "DELETE FROM organizations WHERE slug = $1", [@slug])
    Postgrex.query!(conn, "DELETE FROM git_apps WHERE slug = 'bree-test'", [])

    Postgrex.query!(conn, "DELETE FROM git_webhook_deliveries WHERE delivery_id = $1", [@delivery])

    Postgrex.query!(conn, "DELETE FROM instance_secrets WHERE name LIKE 'git.github.%'", [])
    Postgrex.query!(conn, "DELETE FROM slack_apps WHERE app_id = 'A-CLUSTER'", [])
    Postgrex.query!(conn, "DELETE FROM instance_secrets WHERE name LIKE 'slack.%'", [])

    Postgrex.query!(
      conn,
      "DELETE FROM audit_events WHERE org_id IS NULL AND user_id IN (SELECT user_id FROM user_emails WHERE email LIKE $1)",
      ["%@#{@slug}.test"]
    )

    Postgrex.query!(
      conn,
      "DELETE FROM users WHERE id IN (SELECT user_id FROM user_emails WHERE email LIKE $1)",
      ["%@#{@slug}.test"]
    )

    Postgrex.query!(conn, "DELETE FROM core_instances WHERE node LIKE 'bree-peer-%'", [])
    GenServer.stop(conn)
  end

  defp wait_until(fun, tries \\ 500) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  defp run_of(message) do
    case Repo.reload(message).run_id do
      nil -> nil
      id -> Repo.get!(Run, id)
    end
  end

  defp os_signal(os_pid, signal), do: {_, 0} = System.cmd("kill", ["-#{signal}", os_pid])

  test "an agent's owner is reached from another node; paused past its lease, it's replaced and does nothing more",
       ctx do
    ctx = cluster(ctx)
    # The peer starts the conversation, so the peer owns its front agent.
    conv = :peer.call(ctx.peer, TestCluster, :create_conversation, [ctx.org, ctx.ada], 30_000)
    front = conv.front_agent
    target = {ctx.org.atespace, front.sandbox_name}
    wait_until(fn -> Claims.owner_node("agent", front.id) == ctx.node end)
    {peer_instance, server} = :peer.call(ctx.peer, TestCluster, :state, [front.id])
    assert is_pid(server)
    owned_at = Claims.epoch("agent", front.id)

    # A message taken on this node reaches the agent's server on the peer.
    {:ok, hello} = Conversations.say(ctx.scope, conv, "hello")
    wait_until(fn -> match?(%Run{status: "completed"}, run_of(hello)) end)
    assert Agents.Server.whereis(front.id) == nil
    assert Bree.FakeRunner.epoch(target) == owned_at

    {:ok, held} = Conversations.say(ctx.scope, conv, "hold on")
    wait_until(fn -> Repo.reload(held).status == "inserted" end)
    wait_until(fn -> Agents.cursor(front.id) == length(Bree.FakeRunner.log(target)) end)

    # The peer stops running, as a stalled VM does, for longer than its lease.
    os_pid = to_string(:peer.call(ctx.peer, :os, :getpid, []))
    os_signal(os_pid, "STOP")
    Process.sleep(trunc(Bree.Instance.lease_s() * 1000) + 1_000)
    assert Claims.owner_node("agent", front.id) == nil

    # This node takes the agent over, and carries its run on.
    Agents.Sweeper.sweep()
    wait_until(fn -> Claims.owner_node("agent", front.id) == node() end)
    {:ok, steer} = Conversations.say(ctx.scope, conv, "carry on here")
    wait_until(fn -> match?(%Run{status: "completed"}, run_of(steer)) end)
    assert run_of(steer).id == run_of(held).id
    taken_at = Claims.epoch("agent", front.id)
    assert taken_at > owned_at
    assert Bree.FakeRunner.epoch(target) == taken_at

    # Work arrives that nobody has taken yet, and the peer wakes believing the agent is its own.
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Agents.ServerSupervisor),
        do: DynamicSupervisor.terminate_child(Agents.ServerSupervisor, pid)

    {:ok, waiting} =
      %Message{
        org_id: front.org_id,
        conversation_id: front.conversation_id,
        agent_id: front.id,
        principal_id: ctx.ada.id,
        source: "human",
        status: "queued"
      }
      |> Message.changeset(%{body: "not for the old owner"})
      |> Repo.insert()

    before =
      {Agents.cursor(front.id), length(Bree.FakeRunner.log(target)), Repo.aggregate(Run, :count)}

    os_signal(os_pid, "CONT")
    :peer.call(ctx.peer, TestCluster, :poke, [front.id])

    wait_until(fn ->
      {instance, server} = :peer.call(ctx.peer, TestCluster, :state, [front.id])
      instance != peer_instance and server == nil
    end)

    # Nothing it did took effect: not in the database, not in the sandbox.
    assert Repo.reload(waiting).status == "queued"

    assert {Agents.cursor(front.id), length(Bree.FakeRunner.log(target)),
            Repo.aggregate(Run, :count)} == before

    assert Bree.FakeRunner.epoch(target) == taken_at
    refute Repo.exists?(from c in Claims.Claim, where: c.instance_id == ^peer_instance)
  end

  @tag :dist_tls
  test "a node that drains mid-run hands its agent and its Slack thread on, and nothing is done twice",
       ctx do
    # One Slack for both nodes, and a workspace connected to the organization.
    url = Bree.TestSlack.start()
    previous = Application.get_env(:bree, Bree.Slack.API)
    Application.put_env(:bree, Bree.Slack.API, url: url)
    on_exit(fn -> Application.put_env(:bree, Bree.Slack.API, previous) end)

    {user, owner} = Bree.Fixtures.member!(ctx.org, "grace", "owner")

    Repo.system(fn ->
      Repo.insert!(%Bree.Slack.App{
        app_id: "A-CLUSTER",
        client_id: "1.2",
        name: "Bree",
        created_by_id: user.id
      })
    end)

    Bree.InstanceSecrets.put("slack.client_secret", "client-secret", nil)

    {:ok, connection} =
      Bree.Slack.install(Scope.new(ctx.org, owner), "code", "https://bree.test/slack/installed")

    {:ok, _} =
      Bree.People.link_identity(user.id, %{
        provider: "slack:T0CLUSTER",
        subject: "UGRACE",
        login: "grace"
      })

    ctx = cluster(ctx, [{Bree.Slack.API, [url: url]}])

    mention = fn ts, text, extra ->
      Jason.encode!(%{
        type: "event_callback",
        team_id: "T0CLUSTER",
        event_id: "Ev#{ts}",
        event:
          Map.merge(
            %{
              "type" => "app_mention",
              "user" => "UGRACE",
              "text" => "<@UBREE> " <> text,
              "ts" => ts,
              "channel" => "C1",
              "team" => "T0CLUSTER"
            },
            extra
          )
      })
    end

    # The peer takes the mention in: the thread and its front agent are the peer's.
    :ok = :peer.call(ctx.peer, TestCluster, :slack_event, [mention.("100.1", "think aloud", %{})])
    wait_until(fn -> Bree.TestSlack.calls("chat.startStream") != [] end)
    thread = Repo.one!(Bree.Slack.Thread)
    front = Bree.Slack.Threads.front_agent(thread)
    target = {ctx.org.atespace, front.sandbox_name}
    thread_key = "#{connection.id}/C1/100.1"
    assert Claims.owner_node("agent", front.id) == ctx.node
    assert Claims.owner_node("slack_thread", thread_key) == ctx.node
    wait_until(fn -> match?(%{status: "streaming"}, Repo.one(Bree.Slack.Post)) end)
    wait_until(fn -> Agents.cursor(front.id) == length(Bree.FakeRunner.log(target)) end)

    # The peer drains while the agent is in the middle of its run.
    summary = :peer.call(ctx.peer, Bree.Drain, :drain, [], 60_000)
    assert %{handed: 2, cold: 0, kept: 0, gaps_ms: gaps} = summary
    IO.puts("\nhandoff gaps, agent and thread: #{inspect(gaps)} ms")
    assert Enum.max(gaps) < 2_000
    assert Claims.owner_node("agent", front.id) == node()
    assert Claims.owner_node("slack_thread", thread_key) == node()
    assert {_, nil} = :peer.call(ctx.peer, TestCluster, :state, [front.id])
    assert is_pid(Agents.Server.whereis(front.id))

    # The thread goes on here: the next mention steers the run, and the reply ends in the same message.
    :ok = Bree.Slack.Events.receive(mention.("100.2", "go on", %{"thread_ts" => "100.1"}))
    wait_until(fn -> Bree.TestSlack.calls("chat.stopStream") != [] end)
    wait_until(fn -> match?(%{status: "posted"}, Repo.one(Bree.Slack.Post)) end)

    # Nothing was done twice.
    assert [_, _] = Bree.FakeRunner.prompts(target)
    assert [%Run{status: "completed"}] = Repo.all(from r in Run, where: r.agent_id == ^front.id)
    assert Repo.aggregate(from(m in Message, where: m.source == "core"), :count) == 0

    assert length(Bree.TestSlack.calls("chat.startStream")) == 1
    assert length(Bree.TestSlack.calls("chat.stopStream")) == 1
    assert Bree.TestSlack.calls("chat.postMessage") == []
    [%{"ts" => stopped}] = Bree.TestSlack.calls("chat.stopStream")
    assert %Bree.Slack.Post{status: "posted", ts: ^stopped} = Repo.one!(Bree.Slack.Post)

    streamed =
      Enum.map_join(
        Bree.TestSlack.calls("chat.startStream") ++
          Bree.TestSlack.calls("chat.appendStream") ++ Bree.TestSlack.calls("chat.stopStream"),
        &(&1["markdown_text"] || "")
      )

    assert streamed =~ ~r/^Thinking\.\n\nsteered: From Grace/
    wait_until(fn -> not Agents.busy?(front.id) end)
  end

  test "one node at a time takes in a GitHub thread's mentions, and its reply is posted once",
       ctx do
    url = Bree.TestGitHub.serve()
    github = [api_url: url, redeliver_after_ms: nil]
    previous = Application.get_env(:bree, Bree.GitProviders.GitHub)
    Application.put_env(:bree, Bree.GitProviders.GitHub, github)
    on_exit(fn -> Application.put_env(:bree, Bree.GitProviders.GitHub, previous) end)

    start_supervised!({Bree.TestGitHub, self()})
    Bree.TestGitHub.writers(["grace"])
    Bree.TestGitHub.issue(12, title: "Login is broken")

    {user, owner} = Bree.Fixtures.member!(ctx.org, "grace", "owner")
    repo = Bree.Fixtures.github!(ctx.org, owner)
    Bree.Fixtures.link_github!(user, "grace", "1001")
    ctx = cluster(ctx, [{Bree.GitProviders.GitHub, github}], app: true)

    grace = Bree.TestGitHub.user("grace", 1001)

    :accepted =
      Bree.GitWebhooks.receive(
        Bree.GitProviders.GitHub,
        %{id: @delivery, event: "issue_comment"},
        Jason.encode!(%{
          "action" => "created",
          "installation" => %{"id" => 7},
          "repository" => %{"id" => 555},
          "sender" => grace,
          "issue" => %{"number" => 12},
          "comment" => %{
            "id" => 1,
            "body" => "@bree-test what's wrong?",
            "user" => grace,
            "created_at" => DateTime.to_iso8601(DateTime.utc_now())
          }
        })
      )

    job = %Oban.Job{
      args: %{"org_id" => ctx.org.id, "repository_id" => repo.id, "number" => 12}
    }

    # While the peer holds the thread, a job here waits.
    {:ok, holder} =
      :peer.call(ctx.peer, Bree.TestGitHub, :hold, [ctx.org.id, repo.id, 12], 60_000)

    assert Claims.owner_node("github_thread", "#{repo.id}/12") == ctx.node
    assert {:snooze, _} = Bree.Jobs.GitHubMentions.perform(job)
    assert %{status: "received", attempts: 0} = Repo.one!(Bree.GitHub.Mention)

    send(holder, :release)
    wait_until(fn -> Claims.owner_node("github_thread", "#{repo.id}/12") == nil end)

    # The peer takes it in; the same job here finds nothing left to do.
    assert :ok = :peer.call(ctx.peer, Bree.Jobs.GitHubMentions, :perform, [job], 30_000)
    assert :ok = Bree.Jobs.GitHubMentions.perform(job)
    assert %{status: "routed"} = Repo.one!(Bree.GitHub.Mention)
    thread = Repo.one!(Bree.GitHub.Thread)
    front = Bree.GitHub.Threads.front_agent(thread)

    # Whichever node runs the mention's comment job, it's posted once.
    wait_until(fn ->
      match?(%{run_id: id} when is_binary(id), Repo.one(Bree.GitHub.Post))
    end)

    post_job =
      Bree.Jobs.GitHubPost.for(ctx.org.id, "mention", Repo.one!(Bree.GitHub.Post).subject_id)

    args = Jason.decode!(Jason.encode!(post_job.changes.args))

    task =
      Task.async(fn ->
        Bree.Jobs.GitHubPost.perform(%Oban.Job{args: args, attempt: 1, max_attempts: 5})
      end)

    remote =
      :peer.call(
        ctx.peer,
        Bree.Jobs.GitHubPost,
        :perform,
        [%Oban.Job{args: args, attempt: 1, max_attempts: 5}],
        30_000
      )

    results = [Task.await(task), remote]
    assert Enum.all?(results, &(&1 == :ok or match?({:snooze, _}, &1)))
    wait_until(fn -> match?(%{status: "posted"}, Repo.one(Bree.GitHub.Post)) end)

    replies =
      for {:github, "POST", "/repositories/555/issues/12/comments", %{"body" => b}} <-
            drain_github(),
          do: b

    assert [reply] = replies
    assert reply =~ "echo: From Grace"
    wait_until(fn -> not Agents.busy?(front.id) end)
  end

  defp drain_github(acc \\ []) do
    receive do
      {:github, _, _, _} = call -> drain_github([call | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end

  test "an eviction is the agent's: handed the agent mid-wait, a node suspends it when the wait is over, not its own",
       ctx do
    test = self()

    stub(Bree.SubstrateMock, :suspend_actor, fn _, name, mode ->
      send(test, {:suspended, name, mode})
      {:ok, %{}}
    end)

    settings = [
      idle_ms: 600_000,
      front_idle_ms: 600_000,
      provision_retry_ms: 20,
      provision_wait_ms: 0,
      eviction_wait_ms: 4_000
    ]

    previous = Application.get_env(:bree, Agents.Server)
    Application.put_env(:bree, Agents.Server, settings)
    on_exit(fn -> Application.put_env(:bree, Agents.Server, previous) end)

    ctx = cluster(ctx, [{Agents.Server, settings}])
    conv = :peer.call(ctx.peer, TestCluster, :create_conversation, [ctx.org, ctx.ada], 30_000)
    front = conv.front_agent
    name = front.sandbox_name
    target = {ctx.org.atespace, name}
    wait_until(fn -> Claims.owner_node("agent", front.id) == ctx.node end)

    {:ok, held} = Conversations.say(ctx.scope, conv, "hold on")
    wait_until(fn -> Repo.reload(held).status == "inserted" end)

    # The sandbox's worker is going away while the peer owns the agent, which is at work.
    Bree.FakeRunner.signal(target)
    wait_until(fn -> Repo.reload(front).evicted_at != nil end)
    evicted_at = Repo.reload(front).evicted_at

    Process.sleep(2_000)
    assert %{handed: 1} = :peer.call(ctx.peer, Bree.Drain, :drain, [], 60_000)
    assert Claims.owner_node("agent", front.id) == node()
    refute_received {:suspended, _, _}

    # A wait counted from the handoff would end a second later than this allows.
    assert_receive {:suspended, ^name, :sync}, 3_000
    assert DateTime.diff(DateTime.utc_now(), evicted_at, :millisecond) >= 4_000
    wait_until(fn -> Repo.reload(front).evicted_at == nil end)

    {:ok, steer} = Conversations.say(ctx.scope, conv, "carry on here")
    wait_until(fn -> match?(%Run{status: "completed"}, run_of(steer)) end)
    assert run_of(steer).id == run_of(held).id
  end

  defp last_epoch do
    %{rows: [[last]]} = Bree.Repo.Postgres.query!("SELECT last_value FROM coordinator_epochs")
    last
  end

  # The peer owns a conversation's front agent, which is in the middle of a run.
  defp peer_at_work(ctx) do
    conv = :peer.call(ctx.peer, TestCluster, :create_conversation, [ctx.org, ctx.ada], 30_000)
    front = conv.front_agent
    target = {ctx.org.atespace, front.sandbox_name}
    wait_until(fn -> Claims.owner_node("agent", front.id) == ctx.node end)
    {:ok, held} = Conversations.say(ctx.scope, conv, "hold on")
    wait_until(fn -> Repo.reload(held).status == "inserted" end)
    wait_until(fn -> Agents.cursor(front.id) == length(Bree.FakeRunner.log(target)) end)
    {conv, front, target, held}
  end

  test "an owner whose runner has seen an epoch the database never gave moves the sequence past it, and goes on",
       ctx do
    ctx = cluster(ctx)
    {conv, front, target, held} = peer_at_work(ctx)
    owner = :peer.call(ctx.peer, TestCluster, :state, [front.id])

    # As after a failover that lost commits: the runner was shown an epoch the database doesn't have.
    lost = last_epoch() + 50
    Bree.FakeRunner.see_epoch(target, lost)

    wait_until(fn -> Claims.epoch("agent", front.id) > lost end)
    assert last_epoch() > lost
    assert Claims.owner_node("agent", front.id) == ctx.node
    assert :peer.call(ctx.peer, TestCluster, :state, [front.id]) == owner

    {:ok, steer} = Conversations.say(ctx.scope, conv, "carry on")
    wait_until(fn -> match?(%Run{status: "completed"}, run_of(steer)) end)
    assert run_of(steer).id == run_of(held).id
    assert Bree.FakeRunner.epoch(target) == Claims.epoch("agent", front.id)
  end

  test "a node answered by another Postgres server stops what it owns, moves epochs far ahead, and starts again from the database",
       ctx do
    ctx = cluster(ctx)
    {conv, front, target, held} = peer_at_work(ctx)
    {first, server} = :peer.call(ctx.peer, TestCluster, :state, [front.id])
    assert is_pid(server)
    before = last_epoch()

    :peer.call(ctx.peer, TestCluster, :forget_server, [])

    wait_until(fn ->
      {instance, _} = :peer.call(ctx.peer, TestCluster, :state, [front.id])
      instance != first
    end)

    assert last_epoch() >= before + 1_000_000
    refute Repo.exists?(from c in Claims.Claim, where: c.instance_id == ^first)

    # Whoever owns the agent next reads where it was from the database, at an epoch no runner has seen.
    Agents.Sweeper.sweep()
    {:ok, steer} = Conversations.say(ctx.scope, conv, "carry on")
    wait_until(fn -> match?(%Run{status: "completed"}, run_of(steer)) end)
    assert run_of(steer).id == run_of(held).id
    assert Claims.epoch("agent", front.id) > before + 1_000_000
    assert [_, _] = Bree.FakeRunner.prompts(target)
  end

  describe "a node serving requests, its database behind a proxy" do
    setup do
      proxy = start_supervised!({Bree.TestProxy, Bree.Repo.Postgres.config()[:port]})
      [api, webhooks] = free_ports(2)
      Bree.InstanceSecrets.put("slack.signing_secret", "signing-secret", nil)

      env = [
        {BreeWeb.Endpoint,
         Keyword.merge(Application.get_env(:bree, BreeWeb.Endpoint),
           http: [ip: {127, 0, 0, 1}, port: api],
           server: true
         )},
        {BreeWeb.Webhooks, [server: true, ip: {127, 0, 0, 1}, port: webhooks]},
        {Bree.Owning, [retry_ms: 100]}
      ]

      postgres = [
        hostname: "127.0.0.1",
        port: Bree.TestProxy.port(proxy),
        backoff_min: 50,
        backoff_max: 200,
        queue_target: 200,
        queue_interval: 200
      ]

      %{
        proxy: proxy,
        boot: fn ctx -> cluster(ctx, env, app: true, postgres: postgres) end,
        api: "http://127.0.0.1:#{api}",
        webhooks: "http://127.0.0.1:#{webhooks}"
      }
    end

    defp free_ports(n) do
      sockets = for _ <- 1..n, do: elem(:gen_tcp.listen(0, ip: {127, 0, 0, 1}), 1)
      ports = for socket <- sockets, do: elem(:inet.port(socket), 1)
      Enum.each(sockets, &:gen_tcp.close/1)
      ports
    end

    # Each asks the database something before it answers.
    defp api_status(ctx) do
      Req.get!(ctx.api <> "/api/v0/me", auth: {:bearer, "bree_at_unknown"}, retry: false).status
    end

    defp webhook_status(ctx) do
      Req.post!(ctx.webhooks <> "/webhooks/slack/events", body: "{}", retry: false).status
    end

    defp probe(ctx, path), do: Req.get!(ctx.api <> path, retry: false).status

    test "goes on serving when the database goes away, owns nothing meanwhile, and owns again when it's back",
         ctx do
      ctx = ctx.boot.(ctx)
      conv = :peer.call(ctx.peer, TestCluster, :create_conversation, [ctx.org, ctx.ada], 30_000)
      front = conv.front_agent
      wait_until(fn -> Claims.owner_node("agent", front.id) == ctx.node end)
      {first, server} = :peer.call(ctx.peer, TestCluster, :state, [front.id])
      assert is_pid(server)
      assert api_status(ctx) == 401
      assert webhook_status(ctx) == 401
      assert probe(ctx, "/readyz") == 200

      Bree.TestProxy.cut(ctx.proxy)

      # What the node owned stops with its instance.
      wait_until(fn -> not :peer.call(ctx.peer, Bree.Instance, :live?, []) end, 1_000)
      wait_until(fn -> :peer.call(ctx.peer, TestCluster, :state, [front.id]) == {first, nil} end)
      wait_until(fn -> Claims.owner_node("agent", front.id) == nil end)

      # It still answers: at once, and with a status a client retries.
      {took, status} = :timer.tc(fn -> api_status(ctx) end, :millisecond)
      assert status == 503
      assert took < 2_000
      assert webhook_status(ctx) == 503
      assert probe(ctx, "/livez") == 200
      assert probe(ctx, "/readyz") == 200

      Bree.TestProxy.restore(ctx.proxy)

      wait_until(fn -> api_status(ctx) == 401 end)
      assert webhook_status(ctx) == 401
      wait_until(fn -> :peer.call(ctx.peer, Bree.Instance, :id, []) != first end)

      # The same VM owns again.
      again = :peer.call(ctx.peer, TestCluster, :create_conversation, [ctx.org, ctx.ada], 30_000)
      wait_until(fn -> Claims.owner_node("agent", again.front_agent.id) == ctx.node end)
    end

    test "starts and answers while the database doesn't, and is ready once it does", ctx do
      Bree.TestProxy.hold(ctx.proxy)
      ctx = ctx.boot.(ctx)

      assert probe(ctx, "/livez") == 200
      assert probe(ctx, "/readyz") == 503
      assert api_status(ctx) == 503
      assert webhook_status(ctx) == 503
      refute :peer.call(ctx.peer, Bree.Instance, :live?, [])

      Bree.TestProxy.restore(ctx.proxy)

      wait_until(fn -> probe(ctx, "/readyz") == 200 end)
      wait_until(fn -> :peer.call(ctx.peer, Bree.Instance, :live?, []) end)
      assert api_status(ctx) == 401
      assert webhook_status(ctx) == 401
    end
  end
end
