defmodule Bree.TestCluster do
  @moduledoc """
  A second core node for tests (ADR 0028), started with OTP's `:peer`: its
  own VM, instance and database connections, clustered with the test's node.
  It runs what owns agents, and reaches the test node's `Bree.FakeRunner`, so
  both nodes talk to the same sandboxes, as they would through the router.

  The peer distributes as this VM was started to: over TLS under
  `bin/test-dist-tls`, otherwise over plain TCP.
  """

  @doc """
  Makes this VM a distributed node, starting epmd first: a CI runner or a
  machine just booted has none running.
  """
  def distribute do
    unless Node.alive?() do
      epmd =
        System.find_executable("epmd") ||
          Path.join([:code.root_dir(), "erts-#{:erlang.system_info(:version)}", "bin", "epmd"])

      {_, 0} = System.cmd(epmd, ["-daemon"])
      {:ok, _} = Node.start(:"bree-test-#{System.unique_integer([:positive])}@127.0.0.1")
    end

    :ok
  end

  @doc """
  Starts distribution here and a peer clustered with this node. Returns
  `{peer, node}`. `env` is merged into the peer's configuration.

  With `app: true` the peer runs the application's whole supervision tree,
  serving HTTP on the ports its configuration names, and `postgres:` is merged into its
  database's configuration.
  """
  def start(env \\ [], opts \\ []) do
    extra = env
    distribute()

    args =
      Enum.flat_map(:code.get_path(), &[~c"-pa", &1]) ++
        [~c"-setcookie", Atom.to_charlist(Node.get_cookie())] ++
        Enum.flat_map([:proto_dist, :ssl_dist_optfile], fn arg ->
          case :init.get_argument(arg) do
            {:ok, [[value]]} -> [~c"-#{arg}", value]
            :error -> []
          end
        end)

    {:ok, peer, node} =
      :peer.start(%{
        name: :"bree-peer-#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: args
      })

    env =
      :bree
      |> Application.get_all_env()
      |> Keyword.update!(
        Bree.Repo.Postgres,
        &(&1
          |> Keyword.delete(:pool)
          |> Keyword.put(:pool_size, 5)
          |> Keyword.merge(opts[:postgres] || []))
      )
      |> Keyword.merge([
        {Bree.Runner, [impl: Bree.TestCluster.Runner]},
        {Bree.Substrate, [impl: Bree.TestCluster.Substrate]},
        {Bree.Agents.Server,
         [idle_ms: 600_000, front_idle_ms: 600_000, provision_retry_ms: 20, provision_wait_ms: 0]},
        {Bree.Agents.Sweeper, [enabled: false]},
        {Bree.Instance, [heartbeat_ms: 500]},
        {:test_node, node()}
      ])
      |> Keyword.merge(extra)

    {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:elixir])
    boot = if opts[:app], do: :boot_app, else: :boot
    :ok = :peer.call(peer, __MODULE__, boot, [env], 30_000)
    true = Node.connect(node)
    {:ok, info} = :net_kernel.node_info(node)
    {:net_address, _, _, protocol, _} = info[:address]

    unless protocol == if(tls?(), do: :tls, else: :tcp),
      do: raise("the peer is connected over #{protocol}")

    known_as(node())
    {peer, node}
  end

  @doc "Whether this VM distributes over TLS."
  def tls?, do: :init.get_argument(:proto_dist) == {:ok, [[~c"inet_tls"]]}

  # An instance says which node it is with each heartbeat: this node's was
  # started before it had a name.
  defp known_as(name, tries \\ 400) do
    %{rows: [[recorded]]} =
      Bree.Repo.Postgres.query!("SELECT node FROM core_instances WHERE id = $1", [
        Ecto.UUID.dump!(Bree.Instance.id())
      ])

    cond do
      recorded == Atom.to_string(name) -> :ok
      tries == 0 -> raise "this node's instance never recorded its name"
      true -> Process.sleep(25) && known_as(name, tries - 1)
    end
  end

  @doc false
  def boot(env) do
    Application.put_all_env(bree: env, logger: [level: :warning])

    for app <- [:logger, :postgrex, :ecto_sql, :phoenix_pubsub, :jason, :jose, :uuidv7, :req],
        do: {:ok, _} = Application.ensure_all_started(app)

    owning = [
      Bree.Instance,
      Bree.Claims.Janitor,
      Bree.Agents.Supervisor,
      {Registry, keys: :unique, name: Bree.Builds.Runs},
      Bree.Slack.Supervisor
    ]

    children = [
      Bree.Repo.Postgres,
      {Phoenix.PubSub, name: Bree.PubSub},
      {Registry, keys: :unique, name: Bree.GitHub.Locks},
      %{
        id: :owning,
        type: :supervisor,
        start: {Supervisor, :start_link, [owning, [strategy: :rest_for_one, max_restarts: 100]]}
      }
    ]

    {:ok, pid} = Supervisor.start_link(children, strategy: :one_for_one)
    Process.unlink(pid)
    :ok
  end

  @doc false
  def boot_app(env) do
    # As deployed, Oban starts without asking the database anything.
    env =
      Keyword.update!(
        env,
        Oban,
        &Keyword.merge(&1,
          testing: :disabled,
          queues: env[:peer_oban_queues] || false,
          plugins: false
        )
      )

    Application.put_all_env(
      bree: env,
      logger: [level: :critical],
      phoenix: [json_library: Jason, plug_init_mode: :runtime]
    )

    # Not as an application: Mox's server has one name in the whole cluster,
    # and belongs to the test's node.
    :ok = Application.load(:bree)

    for app <- Application.spec(:bree, :applications),
        app != :mox,
        do: {:ok, _} = Application.ensure_all_started(app)

    {:ok, pid} = Bree.Application.start(:normal, [])
    Process.unlink(pid)
    :ok
  end

  @doc "Runs on the peer: starts a conversation there, so its front agent is the peer's."
  def create_conversation(org, principal) do
    Bree.Repo.put_org(org.id)
    {:ok, conversation} = Bree.Conversations.create(Bree.Scope.new(org, principal))
    conversation
  end

  @doc "Runs on the peer: takes in a Slack event, so its thread and the thread's agent are the peer's."
  def slack_event(body), do: Bree.Slack.Events.receive(body)

  @doc "Runs on the peer: this node's instance id, and its server for the agent, if any."
  def state(agent_id), do: {Bree.Instance.id(), Bree.Agents.Server.whereis(agent_id)}

  @doc "Runs on the peer: its instance started on another Postgres server than the one answering now."
  def forget_server do
    :sys.replace_state(Bree.Instance, &%{&1 | server: ~U[2000-01-01 00:00:00.000000Z]})
    :ok
  end

  @doc "Runs on the peer: tells the agent's server here, if there is one, to look for work."
  def poke(agent_id) do
    with pid when is_pid(pid) <- Bree.Agents.Server.whereis(agent_id),
         do: GenServer.cast(pid, :kick)

    :ok
  end

  @doc "Runs on the peer: a call of a tool, as the core's MCP server makes it."
  def call_tool(ctx, name, args),
    do: Bree.Repo.with_org(ctx.org.id, fn -> Bree.Tools.call(ctx, name, args) end)

  @doc false
  def as(epoch, function, args) do
    Bree.Runner.put_epoch(epoch)
    apply(Bree.FakeRunner, function, args)
  end
end

defmodule Bree.TestCluster.Runner do
  @moduledoc "The peer's runner: the test node's `Bree.FakeRunner`, asked with the caller's epoch."
  @behaviour Bree.Runner

  defp call(function, args) do
    :erpc.call(
      Application.fetch_env!(:bree, :test_node),
      Bree.TestCluster,
      :as,
      [Bree.Runner.epoch(), function, args]
    )
  catch
    _, reason -> {:error, %{status: nil, error: "unreachable", message: inspect(reason)}}
  end

  @impl true
  def info(t), do: call(:info, [t])
  @impl true
  def put_session(t, body), do: call(:put_session, [t, body])
  @impl true
  def send_acp(t, message), do: call(:send_acp, [t, message])
  @impl true
  def put_git(t, identity), do: call(:put_git, [t, identity])
  @impl true
  def start_services(t, services), do: call(:start_services, [t, services])
  @impl true
  def exec(t, body), do: call(:exec, [t, body])
  @impl true
  def archive_files(t, body), do: call(:archive_files, [t, body])
  @impl true
  def copy_files(from, to, body), do: call(:copy_files, [from, to, body])
  @impl true
  def copy_session(from, to, harness, cwd), do: call(:copy_session, [from, to, harness, cwd])
  @impl true
  def proxy(t, method, port, path, body, timeout_ms),
    do: call(:proxy, [t, method, port, path, body, timeout_ms])

  @impl true
  def stream_log(t, after_seq, _wait, fun) do
    with {:ok, entries} <- call(:read_log, [t, after_seq]) do
      Enum.each(entries, fun)
      Process.sleep(10)
      :ok
    end
  end
end

defmodule Bree.TestCluster.Substrate do
  @moduledoc "The peer's Substrate: every sandbox it's asked for exists."
  def create_actor(_atespace, name, _template), do: {:ok, %{name: name}}
  def fork_actor(_atespace, name, _template, _tag), do: {:ok, %{name: name}}
  def put_egress_policy(_atespace, _name, _rules), do: {:ok, %{}}
  def suspend_actor(_atespace, _name, _mode), do: {:ok, %{}}
  def get_actor(_atespace, name), do: {:ok, %Bree.Substrate.Actor{name: name, state: :running}}
  def list_actors(_atespace), do: {:ok, []}
  def list_workers, do: {:ok, []}
  def delete_actor(_atespace, _name), do: {:ok, %{}}
end
