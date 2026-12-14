defmodule Bree.Runner.HTTP do
  @moduledoc """
  Reaches runners through Substrate's router over mTLS, addressing the sandbox with
  `ate-target-actor`. Config (`:bree, Bree.Runner`): `router_url`, `router_server_name`,
  `ca_file`, `client_cert_file` (certificate chain and key), `signing_key_file`.
  """
  @behaviour Bree.Runner

  @token_ttl 120
  @copy_timeout 600_000

  @impl true
  def info(t), do: request(t, :get, "/v1/info")

  @impl true
  def put_session(t, body),
    do: request(t, :put, "/v1/session", json: body, receive_timeout: 120_000)

  @impl true
  def send_acp(t, message),
    do: request(t, :post, "/v1/acp", json: message, receive_timeout: 120_000)

  @impl true
  def put_git(t, identity), do: request(t, :put, "/v1/git", json: identity)

  @impl true
  def start_services(t, services),
    do: request(t, :post, "/v1/services", json: %{services: services}, receive_timeout: 180_000)

  @impl true
  def exec(t, body),
    do:
      request(t, :post, "/v1/exec",
        json: body,
        receive_timeout: (Map.get(body, :timeout_s, 600) + 30) * 1000
      )

  @impl true
  def archive_files(t, body), do: archive(t, :post, "/v1/files/archive", json: body)

  @impl true
  def copy_files(from, to, body),
    do: copy({from, :post, "/v1/files/archive", [json: body]}, {to, "/v1/files", []})

  @impl true
  def copy_session(from, to, harness, cwd),
    do:
      copy(
        {from, :get, "/v1/session/archive", []},
        {to, "/v1/session/archive", [params: [harness: harness, cwd: cwd]]}
      )

  # Streams one runner's archive into another's PUT. The writer pulls each
  # chunk, so the core holds at most one.
  defp copy({from, method, path, opts}, {to, put_path, put_opts}) do
    reader = self()

    {writer, ref} =
      spawn_monitor(fn ->
        chunks =
          Stream.repeatedly(fn ->
            send(reader, {:copy_pull, self()})

            receive do
              {:copy_chunk, data} -> data
              :copy_done -> :done
              :copy_abort -> exit(:aborted)
            end
          end)
          |> Stream.take_while(&(&1 != :done))

        exit(
          {:copied,
           request(
             to,
             :put,
             put_path,
             put_opts ++
               [
                 body: chunks,
                 headers: [{"content-type", "application/gzip"}],
                 receive_timeout: @copy_timeout
               ]
           )}
        )
      end)

    into = fn {:data, data}, {req, resp} ->
      cond do
        resp.status not in 200..299 ->
          {:cont, {req, %{resp | body: (resp.body || "") <> data}}}

        pull(writer, ref) ->
          send(writer, {:copy_chunk, data})
          {:cont, {req, resp}}

        true ->
          {:halt, {req, Req.Response.put_private(resp, :copy, :writer_gone)}}
      end
    end

    read = request(from, method, path, opts ++ [into: into, receive_timeout: @copy_timeout])

    case read do
      {:ok, %Req.Response{} = resp} when not is_map_key(resp.private, :copy) ->
        if pull(writer, ref), do: send(writer, :copy_done)
        written(writer, ref)

      {:ok, _halted} ->
        written(writer, ref)

      {:error, _} = error ->
        send(writer, :copy_abort)
        written(writer, ref)
        error
    end
  end

  defp pull(writer, ref) do
    receive do
      {:copy_pull, ^writer} ->
        true

      {:DOWN, ^ref, :process, _, _} = down ->
        send(self(), down)
        false
    after
      @copy_timeout ->
        Process.exit(writer, :kill)
        false
    end
  end

  defp written(writer, ref) do
    result = await_writer(ref)

    receive do
      {:copy_pull, ^writer} -> :ok
    after
      0 -> :ok
    end

    result
  end

  defp await_writer(ref) do
    receive do
      {:DOWN, ^ref, :process, _, {:copied, result}} ->
        result

      {:DOWN, ^ref, :process, _, reason} ->
        {:error,
         %{status: nil, error: "copy_failed", message: "copying failed: #{inspect(reason)}"}}
    after
      @copy_timeout ->
        {:error, %{status: nil, error: "copy_timeout", message: "copying timed out"}}
    end
  end

  defp archive(t, method, path, opts) do
    case request(t, method, path, [decode_body: false, receive_timeout: 600_000] ++ opts) do
      {:ok, %Req.Response{body: body}} when is_binary(body) ->
        {:ok, body}

      {:ok, other} ->
        {:error,
         %{
           status: nil,
           error: "bad_response",
           message: "expected an archive, got #{inspect(other)}"
         }}

      error ->
        error
    end
  end

  @impl true
  def stream_log(t, after_seq, wait, fun) do
    into = fn {:data, data}, {req, resp} ->
      buffer = Req.Response.get_private(resp, :ndjson, "") <> data
      {lines, [rest]} = buffer |> String.split("\n") |> Enum.split(-1)
      for line <- lines, line != "", do: fun.(Jason.decode!(line))
      {:cont, {req, Req.Response.put_private(resp, :ndjson, rest)}}
    end

    case request(t, :get, "/v1/log",
           params: [after: after_seq, wait: wait],
           receive_timeout: (wait + 15) * 1000,
           into: into
         ) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @impl true
  def proxy(t, method, port, path, body, timeout_ms) do
    opts = [
      body: body || "",
      decode_body: false,
      headers: [
        {"content-type", "application/json"},
        {"bree-proxy-timeout-ms", Integer.to_string(timeout_ms)}
      ],
      receive_timeout: timeout_ms + 15_000
    ]

    case Req.request(new_request(t, method, "/v1/proxy/#{port}#{path}"), opts) do
      {:ok, %Req.Response{status: status, body: body} = resp} ->
        if Req.Response.get_header(resp, "bree-proxied") != [],
          do: {:ok, %{status: status, body: body}},
          else: {:error, runner_error(status, body, method, path)}

      {:error, exception} ->
        {:error, %{status: nil, error: "unreachable", message: Exception.message(exception)}}
    end
  end

  defp runner_error(status, body, method, path) do
    body =
      cond do
        is_map(body) -> body
        is_binary(body) -> with({:ok, %{} = m} <- Jason.decode(body), do: m, else: (_ -> %{}))
        true -> %{}
      end

    %{
      status: status,
      error: body["error"] || "http_#{status}",
      message: body["message"] || "#{method} #{path} returned #{status}",
      epoch: body["epoch"]
    }
  end

  defp new_request(target, method, path) do
    {atespace, sandbox} = target
    config = config()

    Req.new(
      method: method,
      base_url: config[:router_url],
      url: path,
      retry: false,
      receive_timeout: 60_000,
      headers: [
        {"ate-target-actor", "#{atespace}/#{sandbox}"},
        {"authorization", "Bearer " <> token("#{atespace}/#{sandbox}", config)}
      ],
      connect_options: connect_options(config)
    )
  end

  defp request(target, method, path, opts \\ []) do
    req = new_request(target, method, path)

    case Req.request(req, opts) do
      {:ok, %Req.Response{status: status, body: body} = resp} when status in 200..299 ->
        {:ok, if(is_map(body), do: body, else: resp)}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, runner_error(status, body, method, path)}

      {:error, exception} ->
        {:error, %{status: nil, error: "unreachable", message: Exception.message(exception)}}
    end
  end

  defp connect_options(config) do
    if String.starts_with?(config[:router_url], "https:"),
      do: [transport_opts: tls_opts(config)],
      else: []
  end

  defp tls_opts(config) do
    [
      verify: :verify_peer,
      cacertfile: config[:ca_file],
      certs_keys: [client_cert(config[:client_cert_file])],
      server_name_indication: String.to_charlist(config[:router_server_name]),
      versions: [:"tlsv1.3"]
    ]
  end

  # The chain is given in full: OTP would otherwise build it from `cacertfile`, which
  # holds the router's CA, not the client certificate's issuer.
  defp client_cert(file) do
    entries = file |> File.read!() |> :public_key.pem_decode()
    certs = for {:Certificate, der, _} <- entries, do: der
    [{type, der, _}] = for {t, _, _} = e <- entries, t != :Certificate, do: e
    %{cert: certs, key: {type, der}}
  end

  defp token(audience, config) do
    now = System.system_time(:second)
    jwk = JOSE.JWK.from_pem_file(config[:signing_key_file])

    claims = %{
      "aud" => audience,
      "iat" => now,
      "exp" => now + @token_ttl,
      "jti" => UUIDv7.generate()
    }

    claims =
      case Bree.Runner.epoch() do
        nil -> claims
        epoch -> Map.put(claims, "epoch", epoch)
      end

    {_, token} = jwk |> JOSE.JWT.sign(%{"alg" => "EdDSA"}, claims) |> JOSE.JWS.compact()
    token
  end

  defp config, do: Application.fetch_env!(:bree, Bree.Runner)
end
