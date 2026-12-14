defmodule Bree.GoldenCase do
  @moduledoc """
  Golden workflow tests (docs/golden-workflows.md): a real core on two
  nodes, real extension workers built with the SDK, and a simulated world.

    * **Nodes:** this test's node and a peer running the whole application.
      Both serve the API and the webhook listener; workers' and agents'
      calls go through a round-robin proxy, so they land on both; both run
      jobs, so routing and deliveries happen on either.
    * **The world:** a fake GitHub that sends signed webhooks, fakes for
      other company systems, Slack over HTTP, and agents played by the test
      through MCP. Time moves when the test says.

  The test's rows are committed, since the peer has connections of its own,
  and removed when it ends. Run with `mix test --only golden`; the
  extensions repository must be built (`npm run build`).
  """
  use ExUnit.CaseTemplate

  import Ecto.Query, only: [from: 2]
  alias Bree.{Repo, Scope, TestCluster}
  alias Bree.Golden.{FakeAPI, FakeGitHub, RoundRobin, Worker}

  @slug "golden"

  using do
    quote do
      import Bree.GoldenCase
      import Ecto.Query
      alias Bree.Golden.{FakeAPI, FakeGitHub, Worker}
      alias Bree.Repo
      @moduletag :golden
      @moduletag timeout: 300_000
      @moduletag :capture_log
    end
  end

  setup do
    unless Worker.available?(),
      do:
        raise(
          "golden tests need the extensions repository built at #{Worker.root()}: npm ci && npm run build"
        )

    import Mox
    Mox.set_mox_global()
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Bree.Repo.Postgres, sandbox: false)
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
    clean()

    start_supervised!(Bree.FakeRunner)
    saved = for key <- saved_keys(), into: %{}, do: {key, Application.get_env(:bree, key)}

    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)
    stub(Bree.SubstrateMock, :put_egress_policy, fn _, _, _ -> {:ok, %{}} end)
    stub(Bree.SubstrateMock, :suspend_actor, fn _, _, _ -> {:ok, %{}} end)
    stub(Bree.SubstrateMock, :delete_actor, fn _, _ -> {:ok, %{}} end)

    stub(Bree.SubstrateMock, :get_actor, fn _, name ->
      {:ok, %Bree.Substrate.Actor{name: name, state: :running}}
    end)

    github = FakeGitHub.start()
    slack = Bree.TestSlack.start()
    linear = FakeAPI.start(:golden_linear)
    deploy = FakeAPI.start(:golden_deploy)
    admin = FakeAPI.start(:golden_admin)
    [api1, hooks1, api2, hooks2] = free_ports(4)
    proxy = RoundRobin.start(["http://127.0.0.1:#{api1}", "http://127.0.0.1:#{api2}"])

    shared = [
      {Bree.Runner, [impl: Bree.FakeRunner]},
      {Bree.Builder, [impl: Bree.Golden.Builder]},
      {Bree.GitProviders.GitHub,
       [api_url: github, web_url: "https://github.com", req_options: []]},
      {Bree.Slack.API, [url: slack]},
      {Bree.Extensions, [url_workers: true, api_url: proxy <> "/ext/v1"]},
      {Bree.Extensions.Worker, [req_options: []]},
      {Bree.Extensions.Actions.HTTP,
       [
         upstreams: %{
           "api.linear.app" => linear,
           "deploy.acme.test" => deploy,
           "admin.acme.test" => admin
         }
       ]},
      {Bree.Extensions.Deliveries, [backoff_ms: fn _ -> 200 end]},
      {Bree.Tools, Config.Reader.read!("config/config.exs", env: :prod)[:bree][Bree.Tools]}
    ]

    for {k, v} <- shared, do: Application.put_env(:bree, k, v)

    start_supervised!(
      {Bandit, plug: BreeWeb.Endpoint, port: api1, ip: {127, 0, 0, 1}, startup_log: false},
      id: :api
    )

    start_supervised!(
      {Bandit, plug: BreeWeb.Webhooks, port: hooks1, ip: {127, 0, 0, 1}, startup_log: false},
      id: :hooks
    )

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Golden", slug: @slug, atespace: @slug})

    {ada_user, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    {grace_user, grace} = Bree.Fixtures.member!(org, "grace", "member")
    Repo.put_org(org.id)
    repo = Bree.Fixtures.github!(org, ada)
    web = add_repository(org, repo, "acme/web", "556")
    Bree.InstanceSecrets.put("git.github.github.com.webhook_secret", "golden-webhook-secret", nil)
    Bree.Fixtures.link_github!(ada_user, "ada")
    Bree.Fixtures.link_github!(grace_user, "grace")
    FakeGitHub.grant("ada", write: true)
    FakeGitHub.grant("grace")

    Repo.insert!(%Bree.Runtimes.Runtime{
      org_id: org.id,
      status: "ready",
      template: "sandbox-golden",
      spec_digest: "golden"
    })

    scope = Scope.new(org, ada)
    {:ok, _} = Bree.Secrets.put(scope, "anthropic", "anthropic_oauth_token", "sk-ant-oat-golden")
    connection = connect_slack(org, ada, ada_user, grace_user)

    {peer, node} =
      TestCluster.start(
        Keyword.delete(shared, Bree.Runner) ++
          [
            {BreeWeb.Endpoint,
             Keyword.merge(Application.get_env(:bree, BreeWeb.Endpoint),
               http: [ip: {127, 0, 0, 1}, port: api2],
               server: true
             )},
            {BreeWeb.Webhooks, [server: true, ip: {127, 0, 0, 1}, port: hooks2]},
            {:peer_oban_queues,
             [events: 5, extensions: 10, extension_routing: 3, provisioning: 5]}
          ],
        app: true
      )

    os_pid = to_string(:peer.call(peer, :os, :getpid, []))
    start_supervised!(Bree.TestJobs)

    on_exit(fn ->
      stop_peer(peer, os_pid)

      for {k, v} <- saved,
          do: if(v, do: Application.put_env(:bree, k, v), else: Application.delete_env(:bree, k))

      Bree.Clock.reset()
      clean()
    end)

    %{
      org: org,
      ada: ada,
      grace: grace,
      scope: scope,
      repo: repo,
      web: web,
      peer: peer,
      node: node,
      slack: connection,
      hooks: ["http://127.0.0.1:#{hooks1}", "http://127.0.0.1:#{hooks2}"],
      proxy: proxy
    }
  end

  defp saved_keys,
    do: [
      Bree.Runner,
      Bree.Builder,
      Bree.GitProviders.GitHub,
      Bree.Slack.API,
      Bree.Extensions,
      Bree.Extensions.Worker,
      Bree.Extensions.Actions.HTTP,
      Bree.Extensions.Deliveries,
      Bree.Tools
    ]

  defp add_repository(org, api, path, external_id) do
    Repo.with_org(org.id, fn ->
      Repo.insert!(%Bree.Git.Repository{
        org_id: org.id,
        connection_id: api.connection_id,
        provider: "github",
        host: "github.com",
        external_id: external_id,
        path: path,
        default_branch: "main"
      })
    end)
  end

  defp connect_slack(org, owner, ada_user, grace_user) do
    Repo.system(fn ->
      Repo.get_by(Bree.Slack.App, app_id: "A-GOLDEN") ||
        Repo.insert!(%Bree.Slack.App{
          app_id: "A-GOLDEN",
          client_id: "1.2",
          name: "Bree",
          created_by_id: ada_user.id
        })
    end)

    Bree.InstanceSecrets.put("slack.client_secret", "client-secret", nil)
    Bree.InstanceSecrets.put("slack.signing_secret", "golden-signing-secret", nil)

    {:ok, connection} =
      Bree.Slack.install(Scope.new(org, owner), "code", "https://bree.test/slack/installed")

    {:ok, _} =
      Bree.People.link_identity(ada_user.id, %{
        provider: "slack:T0CLUSTER",
        subject: "UADA",
        login: "ada"
      })

    {:ok, _} =
      Bree.People.link_identity(grace_user.id, %{
        provider: "slack:T0CLUSTER",
        subject: "UGRACE",
        login: "grace"
      })

    connection
  end

  ## Helpers for tests

  @doc "Starts the extension's real worker and installs it, approved by the owner."
  def install(ctx, entry) do
    worker = Worker.start(entry)
    {:ok, version, _new} = Bree.Extensions.register_url(ctx.scope, worker.url, worker.secret)
    {:ok, version} = Bree.Extensions.approve(ctx.scope, version.id)
    Map.put(worker, :version, version)
  end

  @doc """
  Installs `entries` (directories of the extensions repository) the way an
  organization does: as its extensions repository, built by Bree, each
  extension in a sandbox of its own forked from the build, approved by the
  owner. Returns the versions, in the order given.
  """
  def install_hosted(ctx, entries) do
    alias Bree.Golden.{Builder, Sandbox}

    Sandbox.start(root: Sandbox.repository(entries), proxy: ctx.proxy)
    Bree.FakeRunner.serve_services(&Sandbox.serve/3)
    Mox.stub(Bree.SubstrateMock, :fork_actor, fn _, name, _, _ -> {:ok, %{name: name}} end)

    ExUnit.Callbacks.on_exit(fn ->
      Sandbox.stop()
      Builder.clear()
    end)

    Builder.define("extensions", "golden-extensions", "golden-contents")

    bree =
      Repo.get_by(Bree.Accounts.Principal, org_id: ctx.org.id, kind: "bree") ||
        Repo.insert!(%Bree.Accounts.Principal{
          org_id: ctx.org.id,
          kind: "bree",
          handle: "bree",
          name: "Bree"
        })

    Repo.insert!(%Bree.Builds.Build{
      org_id: ctx.org.id,
      repository_id: ctx.repo.id,
      environment: "extensions",
      principal_id: bree.id,
      tree: String.duplicate("a", 64),
      ref: "refs/heads/main",
      commit: Builder.commit(),
      digest: "golden-extensions",
      contents: "golden-contents",
      status: "ready",
      template: "golden-extensions-template",
      warm_tag: "golden-extensions-warm",
      runtime: %{
        "services" => %{
          "extension-worker" => %{"run" => "npx bree-extension host", "port" => 8080}
        }
      },
      finished_at: DateTime.utc_now()
    })

    {:ok, _} = Bree.Extensions.Hosting.configure(ctx.scope, ctx.repo.path)
    names = Enum.map(entries, &Path.basename/1)

    versions =
      eventually(
        fn ->
          found =
            Repo.all(
              from v in Bree.Extensions.Version,
                join: e in Bree.Extensions.Extension,
                on: e.id == v.extension_id,
                join: w in Bree.Extensions.HostedWorker,
                on: w.version_id == v.id,
                where: v.origin == "build" and w.status == "ready",
                select: {e.name, v}
            )
            |> Map.new()

          Enum.all?(names, &Map.has_key?(found, &1)) && Enum.map(names, &found[&1])
        end,
        1_200
      )

    for v <- versions do
      {:ok, v} = Bree.Extensions.approve(ctx.scope, v.id)
      v
    end
  end

  @doc "Sends a GitHub webhook to one of the nodes, alternating. Asserts it was taken."
  def github(ctx, event, payload) do
    url = Enum.random(ctx.hooks)
    status = FakeGitHub.webhook(url, event, payload)
    if status not in [200, 202], do: raise("the webhook listener answered #{status} to #{event}")
    :ok
  end

  @doc "Posts to an extension's connector on one of the nodes. Returns the status."
  def connector(ctx, extension, name, headers, body) do
    Req.post!(Enum.random(ctx.hooks) <> "/hooks/golden/#{extension}/#{name}",
      body: body,
      headers: headers,
      retry: false
    ).status
  end

  @doc "Sends a Slack message event to one of the nodes, signed. Returns the event's `ts`."
  def slack_message(ctx, slack_user, channel, text, opts \\ []) do
    ts = opts[:ts] || "#{System.system_time(:second)}.#{System.unique_integer([:positive])}"

    event =
      %{
        "type" => "message",
        "user" => slack_user,
        "text" => text,
        "ts" => ts,
        "channel" => channel,
        "channel_type" => "channel",
        "team" => "T0CLUSTER"
      }
      |> then(&if opts[:thread_ts], do: Map.put(&1, "thread_ts", opts[:thread_ts]), else: &1)

    body =
      Jason.encode!(%{
        type: "event_callback",
        team_id: "T0CLUSTER",
        event_id: "Ev" <> ts,
        event: event
      })

    now = to_string(System.system_time(:second))

    sig =
      "v0=" <>
        (:crypto.mac(:hmac, :sha256, "golden-signing-secret", "v0:#{now}:#{body}")
         |> Base.encode16(case: :lower))

    200 =
      Req.post!(Enum.random(ctx.hooks) <> "/webhooks/slack/events",
        body: body,
        headers: [
          {"content-type", "application/json"},
          {"x-slack-request-timestamp", now},
          {"x-slack-signature", sig}
        ],
        retry: false
      ).status

    ts
  end

  @doc "Clicks a Slack button as `slack_user`, at one of the nodes."
  def click(ctx, slack_user, action_id, value, opts \\ []) do
    payload =
      Jason.encode!(%{
        type: "block_actions",
        team: %{id: "T0CLUSTER"},
        user: %{id: slack_user},
        channel: %{id: opts[:channel] || "C0GOLDEN"},
        message: %{ts: opts[:ts] || "1.1"},
        actions: [
          %{
            action_id: action_id,
            value: value,
            action_ts: "#{System.unique_integer([:positive])}.1"
          }
        ]
      })

    body = URI.encode_query(%{"payload" => payload})
    ts = to_string(System.system_time(:second))

    sig =
      "v0=" <>
        (:crypto.mac(:hmac, :sha256, "golden-signing-secret", "v0:#{ts}:#{body}")
         |> Base.encode16(case: :lower))

    Req.post!(Enum.random(ctx.hooks) <> "/webhooks/slack/interactions",
      body: body,
      headers: [
        {"content-type", "application/x-www-form-urlencoded"},
        {"x-slack-request-timestamp", ts},
        {"x-slack-signature", sig}
      ],
      retry: false
    ).status
  end

  @doc "Calls an MCP tool as `agent`, through the proxy, as its sandbox would. Returns `{:ok, text}` or `{:error, text}`."
  def as_agent(ctx, agent, tool, args) do
    token =
      Bree.SandboxJWT.sign(
        Bree.SandboxJWT.claims(ctx.org.atespace, Repo.reload(agent).sandbox_name)
      )

    resp =
      Req.post!(ctx.proxy <> "/mcp",
        json: %{
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: %{name: tool, arguments: args}
        },
        headers: [
          {"authorization", "Bearer " <> token},
          {"accept", "application/json, text/event-stream"}
        ],
        retry: false,
        receive_timeout: 60_000
      )

    case resp.body do
      %{"result" => %{"isError" => true, "content" => [%{"text" => t} | _]}} -> {:error, t}
      %{"result" => %{"content" => [%{"text" => t} | _]}} -> {:ok, t}
      other -> {:error, inspect(other)}
    end
  end

  @doc "The names of the tools `agent` is offered."
  def tools(ctx, agent) do
    token =
      Bree.SandboxJWT.sign(
        Bree.SandboxJWT.claims(ctx.org.atespace, Repo.reload(agent).sandbox_name)
      )

    Req.post!(ctx.proxy <> "/mcp",
      json: %{jsonrpc: "2.0", id: 1, method: "tools/list", params: %{}},
      headers: [
        {"authorization", "Bearer " <> token},
        {"accept", "application/json, text/event-stream"}
      ],
      retry: false
    ).body["result"]["tools"]
    |> Enum.map(& &1["name"])
  end

  @doc "Moves time forward on both nodes and fires what's due."
  def advance(ctx, ms) do
    Bree.Clock.advance(ms)
    :peer.call(ctx.peer, Bree.Clock, :advance, [ms])
    Bree.Extensions.Timers.fire_due(ctx.org.id)
    :ok
  end

  @doc "The prompts an agent got from the fake runner."
  def prompts(ctx, agent),
    do: Bree.FakeRunner.prompts({ctx.org.atespace, Repo.reload(agent).sandbox_name})

  @doc "Waits until `fun` returns truthy, and returns that."
  def eventually(fun, tries \\ 600) do
    case fun.() do
      falsy when falsy in [nil, false] ->
        if tries == 0,
          do: raise("never happened\n" <> dump()),
          else: Process.sleep(50) && eventually(fun, tries - 1)

      value ->
        value
    end
  end

  @doc "What the extension machinery did, for a failing test's message."
  def dump do
    deliveries =
      Repo.system(fn ->
        Repo.all(from(d in Bree.Extensions.Delivery, order_by: d.position))
      end)
      |> Enum.map(
        &"  #{&1.kind} #{&1.subscription || &1.wait || &1.timer} #{&1.status} attempts=#{&1.attempts} #{&1.last_error}"
      )

    events =
      Repo.system(fn -> Repo.all(from(e in Bree.Events.Event, order_by: e.seq)) end)
      |> Enum.map(
        &"  #{&1.seq} #{&1.source}/#{&1.type}.#{&1.action} #{inspect(&1.causation["principal"])}"
      )

    instances =
      Repo.system(fn -> Repo.all(Bree.Extensions.WorkflowInstance) end)
      |> Enum.map(&"  #{&1.type} #{&1.key} #{&1.status} #{inspect(&1.state)} #{&1.parked_reason}")

    jobs =
      Repo.system(fn ->
        Repo.all(
          from(j in "oban_jobs",
            where: j.state in ["retryable", "discarded"],
            select: {j.worker, j.errors}
          )
        )
      end)

    "events:\n#{Enum.join(events, "\n")}\nworkflow instances:\n#{Enum.join(instances, "\n")}\ndeliveries:\n#{Enum.join(deliveries, "\n")}\nfailing jobs: #{inspect(jobs, limit: 5, printable_limit: 2000)}"
  end

  @doc "An extension's workflow instance by key."
  def instance(key),
    do:
      Repo.one(
        from(a in Bree.Extensions.WorkflowInstance, where: a.key == ^key and a.status != "done")
      )

  @doc "Slack posts (`chat.postMessage`) so far, with their text."
  def slack_posts, do: Bree.TestSlack.calls("chat.postMessage")

  @doc "Slack posts in `channel` whose blocks carry buttons, as `{text, [{label, action_id, value}]}`."
  def slack_buttons(channel) do
    for post <- slack_posts(),
        post["channel"] == channel,
        blocks = post["blocks"],
        blocks != nil do
      blocks = Jason.decode!(blocks)

      buttons =
        for %{"type" => "actions", "elements" => els} <- blocks,
            el <- els,
            do: {el["text"]["text"], el["action_id"], el["value"]}

      {post["text"], buttons}
    end
  end

  ## Teardown

  defp free_ports(n) do
    sockets = for _ <- 1..n, do: elem(:gen_tcp.listen(0, ip: {127, 0, 0, 1}), 1)
    ports = for socket <- sockets, do: elem(:inet.port(socket), 1)
    Enum.each(sockets, &:gen_tcp.close/1)
    ports
  end

  defp stop_peer(peer, os_pid) do
    try do
      :peer.stop(peer)
    catch
      :exit, _ -> :ok
    end

    gone(os_pid)
  end

  defp gone(os_pid, tries \\ 200) do
    case System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true) do
      {_, 0} when tries > 0 -> Process.sleep(25) && gone(os_pid, tries - 1)
      _ -> :ok
    end
  end

  defp clean do
    {:ok, conn} =
      Bree.Repo.Postgres.config()
      |> Keyword.take(~w(hostname port username password database)a)
      |> Postgrex.start_link()

    Postgrex.query!(conn, "SELECT set_config('bree.system', 'on', false)", [])
    Postgrex.query!(conn, "DELETE FROM organizations WHERE slug = $1", [@slug])
    Postgrex.query!(conn, "DELETE FROM slack_apps WHERE app_id = 'A-GOLDEN'", [])

    Postgrex.query!(
      conn,
      "DELETE FROM instance_secrets WHERE name LIKE 'slack.%' OR name LIKE 'git.github.%'",
      []
    )

    Postgrex.query!(conn, "DELETE FROM git_apps", [])

    Postgrex.query!(
      conn,
      "DELETE FROM audit_events WHERE user_id IN (SELECT user_id FROM user_emails WHERE email LIKE $1)",
      ["%@#{@slug}.test"]
    )

    Postgrex.query!(
      conn,
      "DELETE FROM users WHERE id IN (SELECT user_id FROM user_emails WHERE email LIKE $1)",
      ["%@#{@slug}.test"]
    )

    Postgrex.query!(conn, "DELETE FROM core_instances WHERE node LIKE 'bree-peer-%'", [])
    Postgrex.query!(conn, "DELETE FROM oban_jobs", [])
    Postgrex.query!(conn, "DELETE FROM git_webhook_deliveries", [])
    GenServer.stop(conn)
  end
end
