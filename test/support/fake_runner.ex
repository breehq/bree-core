defmodule Bree.FakeRunner do
  @moduledoc """
  An in-memory runner for tests, speaking protocol v1 with a scripted ACP v2
  agent. A prompt is answered with a `messageId`; while idle it starts a run
  that replies `echo: <text>` and goes idle, in two messages for one containing
  `two parts`. A prompt containing `hold` keeps
  the run going until another prompt arrives, which steers it and ends it;
  one containing `think aloud` writes `Thinking.` first.
  `session/cancel` ends a held run as cancelled. The log streams by `seq`.

  It fences as a runner does: a request with an epoch lower than the highest
  it has seen for the sandbox, or with none once it has seen one, is refused.
  """
  @behaviour Bree.Runner
  use Agent

  def start_link(_ \\ []), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  def sessions, do: Agent.get(__MODULE__, &Map.get(&1, :sessions, %{}))
  def log({_, sandbox}), do: Agent.get(__MODULE__, &Map.get(&1, sandbox, []))
  def git({_, sandbox}), do: Agent.get(__MODULE__, &get_in(&1, [:git, sandbox]))

  @doc "The prompts the agent got, in order."
  def prompts(target) do
    for %{"from" => "client", "message" => %{"method" => "session/prompt", "params" => p}} <-
          log(target),
        do: p["prompt"] |> Enum.map_join(&(&1["text"] || &1[:text]))
  end

  @doc "The highest epoch the sandbox's runner has seen."
  def epoch({_, sandbox}), do: Agent.get(__MODULE__, &get_in(&1, [:epochs, sandbox]))

  @doc "Makes the sandbox's runner have seen `epoch`, as a later owner's request would."
  def see_epoch({_, sandbox}, epoch),
    do: Agent.update(__MODULE__, &put_in(&1, [Access.key(:epochs, %{}), sandbox], epoch))

  defp fenced({_, sandbox} = t, fun) do
    epoch = Bree.Runner.epoch()
    highest = epoch(t)

    cond do
      lost?(t) ->
        {:error, %{status: 503, error: "unavailable", message: "the sandbox can't be reached"}}

      highest && (epoch == nil or epoch < highest) ->
        {:error,
         %{
           status: 409,
           error: "stale_owner",
           message: "the agent has a later owner",
           epoch: highest
         }}

      true ->
        if epoch, do: see_epoch({nil, sandbox}, epoch)
        fun.()
    end
  end

  @doc "The sandbox's sandbox is gone, as when its worker dies: nothing reaches its runner."
  def lose({_, sandbox}),
    do:
      Agent.update(__MODULE__, &Map.update(&1, :lost, [sandbox], fn lost -> [sandbox | lost] end))

  def lost?({_, sandbox}), do: Agent.get(__MODULE__, &(sandbox in Map.get(&1, :lost, [])))

  @doc "The sandbox is back as a snapshot taken after `kept` log entries left it: idle, its later log gone."
  def revert({_, sandbox}, kept) do
    Agent.update(__MODULE__, fn state ->
      state
      |> Map.update(:lost, [], &List.delete(&1, sandbox))
      |> Map.update(sandbox, [], &Enum.take(&1, kept))
      |> Map.update(:held, %{}, &Map.delete(&1, sandbox))
    end)
  end

  @doc "Logs that the sandbox's agent started a tool call."
  def tool_call({_, sandbox}) do
    append(sandbox, [
      update(%{"sessionUpdate" => "tool_call", "toolCallId" => "tool-1", "title" => "Run tests"})
    ])
  end

  @impl true
  def info({_, sandbox} = t) do
    fenced(t, fn ->
      {:ok,
       %{
         "last_seq" => length(log(t)),
         "acp_session_id" => session_id(sandbox),
         "features" => Agent.get(__MODULE__, &Map.get(&1, :features, []))
       }}
    end)
  end

  @doc "Logs that the sandbox's runner got SIGTERM, as when Substrate evicts its sandbox."
  def signal({_, sandbox}), do: append(sandbox, [%{"type" => "signal", "signal" => "SIGTERM"}])

  @doc "The features every runner reports from now on."
  def features(list), do: Agent.update(__MODULE__, &Map.put(&1, :features, list))

  @doc "What was run in the sandbox's sandbox: each `exec`'s body."
  def execs({_, sandbox}), do: Agent.get(__MODULE__, &(get_in(&1, [:execs, sandbox]) || []))

  defp session_id(sandbox), do: Agent.get(__MODULE__, &get_in(&1, [:session_ids, sandbox]))

  @doc "Workspace files and session archives, by sandbox: what was put and exported."
  def files({_, sandbox}), do: Agent.get(__MODULE__, &get_in(&1, [:files, sandbox]))

  @doc "Sets a sandbox's workspace files, which `archive_files` returns as a tar."
  def put_workspace({_, sandbox}, files),
    do: Agent.update(__MODULE__, &put_in(&1, [Access.key(:workspaces, %{}), sandbox], files))

  @doc "The next archive or import calls fail with this message."
  def fail_archives(message), do: Agent.update(__MODULE__, &Map.put(&1, :fail_archives, message))

  @impl true
  def archive_files({_, sandbox}, body) do
    with :ok <- archive_failure() do
      files = Agent.get(__MODULE__, &get_in(&1, [:workspaces, sandbox])) || %{}
      wanted = Map.get(body, :paths, [])

      chosen =
        for {path, data} <- files,
            Map.get(body, :tracked, false) or Enum.any?(wanted, &String.starts_with?(path, &1)),
            do: {String.to_charlist(path), data}

      {:ok, tar([{~c"manifest", Jason.encode!(body)} | chosen])}
    end
  end

  @doc "Every new run is held, as one prompted with `hold`, until another prompt steers and ends it."
  def hold_all, do: Agent.update(__MODULE__, &Map.put(&1, :hold_all, true))

  defp hold_all?, do: Agent.get(__MODULE__, &Map.get(&1, :hold_all, false))

  @doc "Copies of workspace files wait from now on, until `release_copies/0`."
  def hold_copies, do: Agent.update(__MODULE__, &Map.put(&1, :hold_copies, true))
  def release_copies, do: Agent.update(__MODULE__, &Map.delete(&1, :hold_copies))

  defp held_copy(sandbox) do
    if Agent.get(__MODULE__, &Map.get(&1, :hold_copies)) do
      Agent.update(__MODULE__, &Map.put(&1, :copying, sandbox))
      Process.sleep(10)
      held_copy(sandbox)
    end
  end

  @doc "The sandbox a held copy is waiting to write to."
  def copying, do: Agent.get(__MODULE__, &Map.get(&1, :copying))

  @impl true
  def copy_files({_, sandbox_from} = from, {_, sandbox}, body) do
    held_copy(sandbox)

    Agent.update(
      __MODULE__,
      &Map.update(&1, :copies, [{sandbox_from, sandbox, body}], fn c ->
        c ++ [{sandbox_from, sandbox, body}]
      end)
    )

    with {:ok, archive} <- archive_files(from, body),
         :ok <- restore_failure(body) do
      Agent.update(__MODULE__, &put_in(&1, [Access.key(:files, %{}), sandbox], archive))

      {:ok,
       if(Map.get(body, :repository) == "local",
         do: %{"files" => 1, "repository" => %{"wants" => 1}},
         else: %{"files" => 1}
       )}
    end
  end

  @doc "Every copy of workspace files: `{from, to, body}`."
  def copies, do: Agent.get(__MODULE__, &Map.get(&1, :copies, []))

  @doc "The next copy of a repository's own work can't be restored."
  def fail_restore, do: Agent.update(__MODULE__, &Map.put(&1, :fail_restore, true))

  defp restore_failure(%{repository: "local"}) do
    if Agent.get_and_update(__MODULE__, &Map.pop(&1, :fail_restore)),
      do: {:error, %{status: 409, error: "repository_not_restored", message: "fetch failed"}},
      else: :ok
  end

  defp restore_failure(_body), do: :ok

  @impl true
  def copy_session({_, from}, {_, sandbox}, _harness, _cwd) do
    with :ok <- archive_failure() do
      archive = tar([{~c"session", "transcript of " <> from}])
      Agent.update(__MODULE__, &put_in(&1, [Access.key(:imported, %{}), sandbox], archive))
      {:ok, %{"files" => 1}}
    end
  end

  def imported({_, sandbox}), do: Agent.get(__MODULE__, &get_in(&1, [:imported, sandbox]))

  defp archive_failure do
    case Agent.get_and_update(__MODULE__, &Map.pop(&1, :fail_archives)) do
      nil -> :ok
      message -> {:error, %{status: 400, error: "bad_archive", message: message}}
    end
  end

  defp tar(entries) do
    {:ok, fd} = :file.open([], [:ram, :read, :write, :binary])

    {:ok, tar} =
      :erl_tar.init(fd, :write, fn
        :write, {fd, data} -> :file.write(fd, data)
        :position, {fd, pos} -> :file.position(fd, pos)
        :read2, {fd, size} -> :file.read(fd, size)
        :close, _fd -> :ok
      end)

    for {name, data} <- entries, do: :ok = :erl_tar.add(tar, data, name, [])
    :ok = :erl_tar.close(tar)
    {:ok, _} = :file.position(fd, 0)
    {:ok, bin} = :file.read(fd, 100_000_000)
    :zlib.gzip(bin)
  end

  @doc "The next `n` session or message requests fail with 503, like a sandbox the router can't reach."
  def unreachable(n), do: Agent.update(__MODULE__, &Map.put(&1, :unreachable, n))

  @impl true
  def put_session(t, body), do: fenced(t, fn -> do_put_session(t, body) end)

  defp do_put_session({_, sandbox}, body) do
    if take_unreachable() do
      {:error, %{status: 503, error: "unavailable", message: "put /v1/session returned 503"}}
    else
      Agent.update(__MODULE__, fn state ->
        Map.update(state, :sessions, %{sandbox => body}, &Map.put(&1, sandbox, body))
      end)

      id = Map.get(body, :acp_session_id) || "sess-" <> sandbox
      Agent.update(__MODULE__, &put_in(&1, [Access.key(:session_ids, %{}), sandbox], id))
      {:ok, %{"harness_state" => "ready", "acp_session_id" => id}}
    end
  end

  @impl true
  def put_git(t, identity), do: fenced(t, fn -> do_put_git(t, identity) end)

  defp do_put_git({_, sandbox}, identity) do
    Agent.update(
      __MODULE__,
      &Map.update(&1, :git, %{sandbox => identity}, fn g -> Map.put(g, sandbox, identity) end)
    )

    {:ok, %{"git" => identity}}
  end

  @impl true
  def send_acp(t, message), do: fenced(t, fn -> do_send_acp(t, message) end)

  defp do_send_acp({_, sandbox} = t, message) do
    message = Jason.decode!(Jason.encode!(message))

    cond do
      take_unreachable() ->
        {:error, %{status: 503, error: "unavailable", message: "post /v1/acp returned 503"}}

      message["method"] == "session/prompt" ->
        append(sandbox, [client(message)])
        prompt(t, message)
        {:ok, %{}}

      message["method"] == "session/cancel" ->
        append(sandbox, [client(message)])

        if held(sandbox) do
          set_held(sandbox, nil)

          append(sandbox, [
            update(%{
              "sessionUpdate" => "state_update",
              "state" => "idle",
              "stopReason" => "cancelled"
            })
          ])
        end

        {:ok, %{}}

      Map.has_key?(message, "result") or Map.has_key?(message, "error") ->
        append(sandbox, [client(message)])
        answered(sandbox, message)
        {:ok, %{}}

      true ->
        append(sandbox, [client(message)])
        {:ok, %{}}
    end
  end

  defp prompt({_, sandbox}, %{"id" => id, "params" => %{"prompt" => [%{"text" => text}]}}) do
    answer = agent(%{"jsonrpc" => "2.0", "id" => id, "result" => %{"messageId" => "u-#{id}"}})

    case held(sandbox) do
      nil ->
        running = update(%{"sessionUpdate" => "state_update", "state" => "running"})

        cond do
          String.contains?(text, "think aloud") ->
            set_held(sandbox, text)
            append(sandbox, [answer, running, chunk("Thinking.")])

          String.contains?(text, "hold") or hold_all?() ->
            set_held(sandbox, text)
            append(sandbox, [answer, running])

          String.contains?(text, "two parts") ->
            append(sandbox, [answer, running, chunk("Part one."), chunk("Part two."), idle()])

          String.contains?(text, "permission") ->
            set_held(sandbox, text)

            append(sandbox, [
              answer,
              running,
              agent(%{
                "jsonrpc" => "2.0",
                "id" => "perm-1",
                "method" => "session/request_permission",
                "params" => %{
                  "sessionId" => "s",
                  "title" => "Run tests",
                  "options" => [
                    %{"optionId" => "yes", "name" => "Allow", "kind" => "allow_once"},
                    %{"optionId" => "no", "name" => "Reject", "kind" => "reject_once"}
                  ]
                }
              })
            ])

          take_failing() ->
            append(sandbox, [
              answer,
              running,
              update(%{
                "sessionUpdate" => "state_update",
                "state" => "idle",
                "stopReason" => "error",
                "error" => %{"message" => "the model failed"}
              })
            ])

          true ->
            append(sandbox, [answer, running, chunk("echo: " <> text), idle()])
        end

      _held ->
        set_held(sandbox, nil)
        append(sandbox, [answer, chunk("steered: " <> text), idle()])
    end
  end

  defp answered(sandbox, %{"id" => "perm-1"} = message) do
    option = get_in(message, ["result", "outcome", "optionId"]) || "none"
    set_held(sandbox, nil)
    append(sandbox, [chunk("permission: " <> option), idle()])
  end

  defp answered(_sandbox, _message), do: :ok

  defp held(sandbox), do: Agent.get(__MODULE__, &get_in(&1, [:held, sandbox]))

  defp set_held(sandbox, value),
    do:
      Agent.update(
        __MODULE__,
        &Map.update(&1, :held, %{sandbox => value}, fn h -> Map.put(h, sandbox, value) end)
      )

  defp client(message), do: %{"type" => "acp", "from" => "client", "message" => message}
  defp agent(message), do: %{"type" => "acp", "from" => "agent", "message" => message}

  defp update(u),
    do:
      agent(%{
        "jsonrpc" => "2.0",
        "method" => "session/update",
        "params" => %{"sessionId" => "s", "update" => u}
      })

  defp chunk(text),
    do:
      update(%{
        "sessionUpdate" => "agent_message_chunk",
        "messageId" => "a-#{System.unique_integer([:positive])}",
        "content" => %{"type" => "text", "text" => text}
      })

  defp idle,
    do:
      update(%{"sessionUpdate" => "state_update", "state" => "idle", "stopReason" => "end_turn"})

  @doc "The next `n` runs that start end in an error."
  def fail_runs(n), do: Agent.update(__MODULE__, &Map.put(&1, :failing, n))

  defp take_failing do
    Agent.get_and_update(__MODULE__, fn state ->
      case Map.get(state, :failing, 0) do
        n when n > 0 -> {true, Map.put(state, :failing, n - 1)}
        _ -> {false, state}
      end
    end)
  end

  defp take_unreachable do
    Agent.get_and_update(__MODULE__, fn state ->
      case Map.get(state, :unreachable, 0) do
        n when n > 0 -> {true, Map.put(state, :unreachable, n - 1)}
        _ -> {false, state}
      end
    end)
  end

  @impl true
  def start_services({_, sandbox} = t, services) do
    serve = Agent.get(__MODULE__, &Map.get(&1, :serve))

    for {name, spec} <- services, serve, port = spec[:port] || spec["port"] do
      url = serve.(t, to_string(name), spec)
      Agent.update(__MODULE__, &put_in(&1, [Access.key(:served, %{}), {sandbox, port}], url))
    end

    Agent.update(__MODULE__, fn state ->
      Map.update(state, :services, %{sandbox => services}, &Map.put(&1, sandbox, services))
    end)

    {:ok, %{"services" => Map.keys(services)}}
  end

  @doc """
  Backs the services fake sandboxes start: `fun.(target, name, spec)` returns
  the base URL of a server standing in for it, which `proxy` forwards to, or
  a function `(method, path, body) -> {status, body}` answering in its place.
  """
  def serve_services(fun), do: Agent.update(__MODULE__, &Map.put(&1, :serve, fun))

  @doc "The services started in the sandbox's sandbox, by name."
  def services({_, sandbox}), do: Agent.get(__MODULE__, &get_in(&1, [:services, sandbox]))

  @doc "The requests proxied to the sandbox's services, in order: `{method, port, path}`."
  def proxied({_, sandbox}), do: Agent.get(__MODULE__, &(get_in(&1, [:proxied, sandbox]) || []))

  @impl true
  def proxy({_, sandbox} = t, method, port, path, body, timeout_ms) do
    fenced(t, fn ->
      Agent.update(__MODULE__, fn state ->
        Map.update(state, :proxied, %{sandbox => [{method, port, path}]}, fn p ->
          Map.update(p, sandbox, [{method, port, path}], &(&1 ++ [{method, port, path}]))
        end)
      end)

      case Agent.get(__MODULE__, &get_in(&1, [:served, {sandbox, port}])) do
        nil ->
          {:error,
           %{status: 404, error: "service_not_found", message: "no service listens on #{port}"}}

        answer when is_function(answer, 3) ->
          {status, body} = answer.(method, path, body)
          {:ok, %{status: status, body: if(is_binary(body), do: body, else: Jason.encode!(body))}}

        url ->
          case Req.request(
                 method: method,
                 url: url <> path,
                 body: body || "",
                 headers: [{"content-type", "application/json"}],
                 decode_body: false,
                 retry: false,
                 receive_timeout: timeout_ms
               ) do
            {:ok, %Req.Response{status: status, body: body}} ->
              {:ok, %{status: status, body: body}}

            {:error, e} ->
              {:error,
               %{status: 502, error: "upstream_unreachable", message: Exception.message(e)}}
          end
      end
    end)
  end

  @doc "The next `exec` exits 1 with `output`."
  def fail_exec(output), do: Agent.update(__MODULE__, &Map.put(&1, :fail_exec, output))

  @impl true
  def exec({_, sandbox}, body) do
    Agent.get_and_update(__MODULE__, fn state ->
      execs = Map.get(state, :execs, %{})
      state = Map.put(state, :execs, Map.update(execs, sandbox, [body], &(&1 ++ [body])))

      case Map.pop(state, :fail_exec) do
        {nil, state} -> {{:ok, %{"exit_code" => 0, "output" => "", "seconds" => 0}}, state}
        {output, state} -> {{:ok, %{"exit_code" => 1, "output" => output, "seconds" => 0}}, state}
      end
    end)
  end

  @impl true
  def stream_log(t, after_seq, _wait, fun) do
    with {:ok, entries} <- read_log(t, after_seq) do
      Enum.each(entries, fun)
      Process.sleep(10)
      :ok
    end
  end

  @doc "The log's entries after `after_seq`, as a request for them would get."
  def read_log({_, sandbox} = t, after_seq) do
    fenced(t, fn ->
      {:ok,
       for(e <- Agent.get(__MODULE__, &Map.get(&1, sandbox, [])), e["seq"] > after_seq, do: e)}
    end)
  end

  defp append(sandbox, events) do
    Agent.update(__MODULE__, fn state ->
      log = Map.get(state, sandbox, [])

      new =
        events
        |> Enum.with_index(length(log) + 1)
        |> Enum.map(fn {e, seq} -> Map.put(e, "seq", seq) end)

      Map.put(state, sandbox, log ++ new)
    end)
  end
end
