defmodule Bree.Golden.Sandbox do
  @moduledoc """
  Hosted extension workers for golden tests. A fake sandbox's
  `extension-worker` service is the real `bree-extension host`, a separate
  OS process serving the extensions under a directory, and its network is
  modelled as Substrate's: the worker's calls to the core go through an
  egress gateway of its own, which puts the sandbox's actor JWT in
  `Authorization` when the worker sent the placeholder.
  """
  @behaviour Plug
  import Plug.Conn

  def start(opts),
    do:
      Agent.start(fn -> %{root: opts[:root], proxy: opts[:proxy], procs: [], servers: []} end,
        name: __MODULE__
      )

  @doc "The extensions repository the sandboxes serve."
  def root, do: Agent.get(__MODULE__, & &1.root)

  @doc """
  A directory laid out as an organization's extensions repository, with
  `entries` (directories of the extensions repository) under `extensions/`.
  """
  def repository(entries) do
    dir = Path.join(System.tmp_dir!(), "golden-extensions-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "extensions"))

    for entry <- entries,
        do:
          File.ln_s!(
            Path.join(Bree.Golden.Worker.root(), entry),
            Path.join([dir, "extensions", Path.basename(entry)])
          )

    dir
  end

  @doc "For `Bree.FakeRunner.serve_services/1`: a sandbox's service, answering through its own network."
  def serve({atespace, sandbox}, "extension-worker", spec) do
    %{root: root, proxy: proxy} = Agent.get(__MODULE__, & &1)
    host = start_host(root, get_in(spec, ["env", "BREE_EXTENSION"]))
    egress = start_egress(atespace, sandbox, proxy)

    fn method, path, body ->
      body = with_api(body, egress <> "/ext/v1")

      resp =
        Req.request!(
          method: method,
          url: host <> path,
          body: body || "",
          headers: [{"content-type", "application/json"}],
          decode_body: false,
          retry: false,
          receive_timeout: 120_000
        )

      {resp.status, resp.body}
    end
  end

  # Substrate sends every connection to the egress gateway; here the core's address in a request names this sandbox's.
  defp with_api(nil, _url), do: nil

  defp with_api(body, url) do
    case Jason.decode(body) do
      {:ok, %{"api" => _} = map} -> Jason.encode!(Map.put(map, "api", url))
      _ -> body
    end
  end

  @doc "Stops every worker process and egress gateway started, and forgets them."
  def stop do
    %{procs: procs, servers: servers, root: root} = Agent.get(__MODULE__, & &1)
    for pid <- procs, do: send(pid, :stop)
    for server <- servers, do: Supervisor.stop(server)
    File.rm_rf!(root)
    Agent.stop(__MODULE__)
  end

  defp start_host(root, only) do
    node = System.find_executable("node") || raise "golden tests need node on PATH"
    cli = Path.join(Bree.Golden.Worker.root(), "packages/extension/dist/src/cli.js")
    caller = self()
    env = if only, do: [{~c"BREE_EXTENSION", String.to_charlist(only)}], else: []

    pid =
      spawn(fn ->
        port =
          Port.open({:spawn_executable, node}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            {:line, 65_536},
            args: [cli, "host", "--root", root, "--port", "0"],
            env: env,
            cd: root
          ])

        loop(port, caller)
      end)

    Agent.update(__MODULE__, &%{&1 | procs: [pid | &1.procs]})

    receive do
      {:host_listening, ^pid, port} -> "http://127.0.0.1:#{port}"
    after
      20_000 -> raise "bree-extension host never said it was listening"
    end
  end

  defp loop(port, caller) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        case Jason.decode(line) do
          {:ok, %{"msg" => "listening", "port" => p}} ->
            send(caller, {:host_listening, self(), p})

          _ ->
            :ok
        end

        loop(port, caller)

      {^port, {:data, {:noeol, _}}} ->
        loop(port, caller)

      {^port, {:exit_status, _}} ->
        :ok

      :stop ->
        {:os_pid, os_pid} = Port.info(port, :os_pid)
        System.cmd("kill", [to_string(os_pid)])
        Port.close(port)
    end
  end

  defp start_egress(atespace, sandbox, proxy) do
    {:ok, server} =
      Bandit.start_link(
        plug: {__MODULE__, {atespace, sandbox, proxy}},
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    Process.unlink(server)
    Agent.update(__MODULE__, &%{&1 | servers: [server | &1.servers]})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, {atespace, sandbox, proxy}) do
    {:ok, body, conn} = read_body(conn, length: 10_000_000)

    headers =
      for {k, v} <- conn.req_headers, k not in ["host", "content-length", "connection"] do
        if k == "authorization" and v == "Bearer placeholder",
          do: {k, "Bearer " <> Bree.SandboxJWT.sign(Bree.SandboxJWT.claims(atespace, sandbox))},
          else: {k, v}
      end

    resp =
      Req.request!(
        method: conn.method |> String.downcase() |> String.to_existing_atom(),
        url: proxy <> conn.request_path,
        headers: headers,
        body: body,
        retry: false,
        decode_body: false,
        receive_timeout: 120_000
      )

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(resp.status, resp.body)
  end
end
