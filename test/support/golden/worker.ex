defmodule Bree.Golden.Worker do
  @moduledoc """
  A real extension worker for golden tests: the TypeScript extension built
  with the SDK, served by `bree-extension serve` as a separate OS process,
  on a free port, with a fresh secret. The extensions repository is
  `BREE_EXTENSIONS_PATH`, `../extensions` by default.
  """

  def root,
    do: System.get_env("BREE_EXTENSIONS_PATH") || Path.expand("../extensions", File.cwd!())

  @doc "Whether the extensions repository is built, so golden tests can run."
  def available? do
    File.exists?(Path.join(root(), "packages/extension/dist/src/cli.js"))
  end

  @doc """
  Starts the worker for `entry` (relative to the extensions repository).
  Returns `%{url, secret, port}`; it's stopped when the test process exits.
  """
  def start(entry) do
    secret = Bree.Extensions.new_worker_secret()
    node = System.find_executable("node") || raise "golden tests need node on PATH"
    cli = Path.join(root(), "packages/extension/dist/src/cli.js")
    test = self()

    pid =
      spawn(fn ->
        port =
          Port.open({:spawn_executable, node}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            {:line, 65_536},
            args: [cli, "serve", Path.join(root(), entry), "--port", "0"],
            env: [{~c"BREE_WORKER_SECRET", String.to_charlist(secret)}],
            cd: root()
          ])

        loop(port, test, nil)
      end)

    receive do
      {:worker_listening, ^pid, port} ->
        ExUnit.Callbacks.on_exit(fn -> send(pid, :stop) end)
        %{url: "http://127.0.0.1:#{port}", secret: secret, port: port, pid: pid}
    after
      20_000 -> raise "the worker for #{entry} never said it was listening"
    end
  end

  @doc "The worker's log lines so far, decoded where they're JSON."
  def logs(%{pid: pid}) do
    send(pid, {:logs, self()})

    receive do
      {:worker_logs, lines} -> lines
    after
      2_000 -> []
    end
  end

  defp loop(port, test, logs) do
    logs = logs || []

    receive do
      {^port, {:data, {:eol, line}}} ->
        decoded =
          case Jason.decode(line) do
            {:ok, %{} = m} -> m
            _ -> line
          end

        case decoded do
          %{"msg" => "listening", "port" => p} -> send(test, {:worker_listening, self(), p})
          _ -> :ok
        end

        loop(port, test, logs ++ [decoded])

      {^port, {:data, {:noeol, _}}} ->
        loop(port, test, logs)

      {^port, {:exit_status, status}} ->
        send(test, {:worker_exited, self(), status})

      {:logs, from} ->
        send(from, {:worker_logs, logs})
        loop(port, test, logs)

      :stop ->
        {:os_pid, os_pid} = Port.info(port, :os_pid)
        System.cmd("kill", [to_string(os_pid)])
        Port.close(port)
    end
  end
end
