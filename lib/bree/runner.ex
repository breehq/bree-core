defmodule Bree.Runner do
  @moduledoc """
  The core's side of the core–runner protocol (`bree-runner/docs/protocol.md`).

  A target is `{atespace, sandbox_name}`. Every call goes through Substrate's router,
  which resumes a suspended sandbox, and carries a short-lived token for that sandbox.
  """

  @type target :: {String.t(), String.t()}
  @type error :: {:error, %{status: integer() | nil, error: String.t(), message: String.t()}}

  @callback info(target) :: {:ok, map()} | error
  @doc "Configures and opens the session. The response's `acp_session_id` goes in every message."
  @callback put_session(target, map()) :: {:ok, map()} | error
  @doc "Sends one JSON-RPC message to the harness. Answers arrive in the log."
  @callback send_acp(target, map()) :: {:ok, map()} | error
  @doc "Who commits are by: `%{name, email}`, or nil."
  @callback put_git(target, map() | nil) :: {:ok, map()} | error
  @doc "Starts services beside the harness and waits until each is ready."
  @callback start_services(target, map()) :: {:ok, map()} | error
  @doc "Runs a command in the workspace: `%{command, env, timeout_s}`."
  @callback exec(target, map()) :: {:ok, map()} | error
  @doc "A gzipped tar of workspace files: `%{paths, tracked, repository}` (ADR 0022)."
  @callback archive_files(target, map()) :: {:ok, binary} | error
  @doc "Streams workspace files (`archive_files`'s body) from one sandbox into another's workspace."
  @callback copy_files(from :: target, to :: target, map()) :: {:ok, map()} | error
  @doc "Streams the harness's session files from one sandbox into another, before its session is configured."
  @callback copy_session(from :: target, to :: target, harness :: String.t(), cwd :: String.t()) ::
              {:ok, map()} | error
  @doc """
  One HTTP request to the service on `port` inside the sandbox. `{:ok, %{status, body}}`
  is the service's own answer, whatever its status; an error is the runner's.
  """
  @callback proxy(
              target,
              method :: :get | :post,
              port :: pos_integer(),
              path :: String.t(),
              body :: binary() | nil,
              timeout_ms :: pos_integer()
            ) ::
              {:ok, %{status: integer(), body: binary()}} | error
  @doc "Streams the log after `after_seq` for up to `wait` seconds, calling `fun` for each entry."
  @callback stream_log(target, non_neg_integer(), non_neg_integer(), (map() -> any())) ::
              :ok | error

  defp impl, do: Application.fetch_env!(:bree, __MODULE__)[:impl]

  @doc """
  Makes the calling process's requests carry `epoch`, the epoch of the claim
  on the agent whose sandbox they go to (ADR 0028). A runner refuses requests
  with an epoch lower than the highest it has seen, and, once it has seen
  one, requests without.
  """
  def put_epoch(epoch), do: Process.put(:bree_runner_epoch, epoch)

  @doc "The epoch the calling process's requests carry, or nil."
  def epoch, do: Process.get(:bree_runner_epoch)

  @doc """
  `exec/2` that runs once per `id` where the runner can: asked again, as after
  a lost connection or by the sandbox's next owner, it waits for the run under
  way or returns how it ended. A runner without `exec_id` runs it each time.
  """
  def exec(t, body, id) do
    if resumable?(t), do: exec(t, Map.put(body, :id, id)), else: exec(t, body)
  end

  @doc "Whether the sandbox's runner keeps keyed execs (`exec_id`)."
  def resumable?(t), do: match?({:ok, true}, feature?(t, "exec_id"))

  defp feature?(t, feature) do
    case info(t) do
      {:ok, %{"features" => features}} when is_list(features) -> {:ok, feature in features}
      {:ok, _} -> {:ok, false}
      error -> error
    end
  end

  def info(t), do: impl().info(t)

  @doc """
  Opens the session, refused when the body asks to replace the harness's prompt
  and the runner can't: an older one ignores the field and appends (ADR 0040).
  """
  def put_session(t, %{system_prompt_mode: _} = body) do
    case feature?(t, "system_prompt_mode") do
      {:ok, true} ->
        impl().put_session(t, body)

      {:ok, false} ->
        {:error,
         %{
           status: 409,
           error: "unsupported_runner",
           message:
             "this profile replaces the harness's prompt, which the sandbox's runner is too old to do"
         }}

      error ->
        error
    end
  end

  def put_session(t, body), do: impl().put_session(t, body)
  def send_acp(t, message), do: impl().send_acp(t, message)
  def put_git(t, identity), do: impl().put_git(t, identity)
  def start_services(t, services), do: impl().start_services(t, services)
  def exec(t, body), do: impl().exec(t, body)
  def archive_files(t, body), do: impl().archive_files(t, body)
  def copy_files(from, to, body), do: impl().copy_files(from, to, body)

  def copy_session(from, to, harness, cwd),
    do: impl().copy_session(from, to, harness, cwd)

  def stream_log(t, after_seq, wait, fun), do: impl().stream_log(t, after_seq, wait, fun)

  def proxy(t, method, port, path, body, timeout_ms),
    do: impl().proxy(t, method, port, path, body, timeout_ms)
end
