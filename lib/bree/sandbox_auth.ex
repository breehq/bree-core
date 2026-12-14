defmodule Bree.SandboxAuth do
  @moduledoc """
  Verifies the actor JWTs that Substrate's egress gateway injects into sandbox traffic.

  The key set is fetched from the issuer's discovery document and cached in
  `:persistent_term`. A token naming an unknown `kid` triggers a refetch, at most once
  per `min_refetch_interval` milliseconds.

  Config (`:bree, Bree.SandboxAuth`):

    * `issuer`: the trusted issuer, compared exactly with `iss` and the discovery document
    * `audience`: the audience `aud` must contain
    * `jwks_connect_url`: where to connect to reach the issuer, when its own host does not
      resolve (only the connect address changes; TLS still checks `server_name`)
    * `ca_file`: CA bundle for the issuer's certificate (system CAs when unset)
    * `server_name`: the name the certificate must carry (the issuer's host when unset)
    * `static_jwks`: a fixed key set (`%{"keys" => [...]}`); nothing is fetched
    * `min_refetch_interval`, `refresh_interval`: milliseconds
    * `req_options`: extra `Req` options for the fetches
  """
  use GenServer
  require Logger

  @algs ~w(ES256 RS256)
  @defaults [min_refetch_interval: 10_000, refresh_interval: 600_000, req_options: []]

  @type identity :: %{
          atespace: String.t(),
          sandbox: String.t(),
          actor_uid: String.t(),
          claims: map
        }
  @type reason ::
          :malformed
          | :unsupported_alg
          | :unknown_kid
          | :bad_signature
          | :bad_issuer
          | :bad_audience
          | :expired
          | :not_yet_valid
          | :not_actor
          | :bad_actor_claim

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc "Verifies a token against the named server's issuer, audience and key set."
  @spec verify(String.t(), atom) :: {:ok, identity} | {:error, reason}
  def verify(token, server \\ __MODULE__)

  def verify(token, server) when is_binary(token) do
    with {:ok, kid, alg} <- header(token),
         {:ok, jwk} <- key(server, kid, alg),
         {:ok, claims} <- check_signature(jwk, alg, token) do
      check_claims(claims, cached(server).config)
    end
  end

  def verify(_, _), do: {:error, :malformed}

  @doc "Fetches the key set now, subject to the rate limit. Returns the key IDs."
  @spec refresh(atom) :: {:ok, [String.t()]} | {:error, term}
  def refresh(server \\ __MODULE__) do
    case GenServer.call(server, :refresh, 30_000) do
      :ok -> {:ok, Map.keys(cached(server).keys)}
      error -> error
    end
  end

  defp header(token) do
    case token |> JOSE.JWT.peek_protected() |> JOSE.JWS.to_map() do
      {_, %{"kid" => kid, "alg" => alg}} when is_binary(kid) and alg in @algs -> {:ok, kid, alg}
      {_, %{"kid" => kid}} when is_binary(kid) -> {:error, :unsupported_alg}
      _ -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  catch
    _, _ -> {:error, :malformed}
  end

  defp key(server, kid, alg) do
    result =
      case Map.fetch(cached(server).keys, kid) do
        {:ok, entry} ->
          {:ok, entry}

        :error ->
          case GenServer.call(server, :refresh, 30_000) do
            :ok -> Map.fetch(cached(server).keys, kid)
            {:error, reason} -> {:error, reason}
          end
      end

    case result do
      {:ok, {jwk, ^alg}} -> {:ok, jwk}
      {:ok, _} -> {:error, :unsupported_alg}
      :error -> {:error, :unknown_kid}
      {:error, :rate_limited} -> {:error, :unknown_kid}
      {:error, reason} -> log_and_deny(reason)
    end
  end

  defp log_and_deny(reason) do
    Logger.error("actor JWT key set unavailable: #{inspect(reason)}")
    {:error, :unknown_kid}
  end

  defp cached(server), do: :persistent_term.get({__MODULE__, server})

  defp put_keys(name, config, keys),
    do: :persistent_term.put({__MODULE__, name}, %{config: config, keys: keys})

  defp check_signature(jwk, alg, token) do
    case JOSE.JWT.verify_strict(jwk, [alg], token) do
      {true, %JOSE.JWT{fields: claims}, _} -> {:ok, claims}
      _ -> {:error, :bad_signature}
    end
  rescue
    _ -> {:error, :malformed}
  end

  defp check_claims(claims, config) do
    now = System.system_time(:second)

    cond do
      claims["iss"] != config[:issuer] -> {:error, :bad_issuer}
      not audience?(claims["aud"], config[:audience]) -> {:error, :bad_audience}
      not (is_integer(claims["exp"]) and claims["exp"] > now) -> {:error, :expired}
      not (is_integer(claims["nbf"]) and claims["nbf"] <= now) -> {:error, :not_yet_valid}
      true -> sandbox(claims)
    end
  end

  defp audience?(aud, expected) when is_list(aud) and is_binary(expected), do: expected in aud
  defp audience?(_, _), do: false

  defp sandbox(%{"sub" => "actor/" <> rest} = claims) do
    with [atespace, name] <- String.split(rest, "/"),
         %{"atespace" => ^atespace, "actorName" => ^name, "actorUID" => uid}
         when is_binary(uid) <- claims["actor.ate.dev"] do
      {:ok, %{atespace: atespace, sandbox: name, actor_uid: uid, claims: claims}}
    else
      _ -> {:error, :bad_actor_claim}
    end
  end

  defp sandbox(_), do: {:error, :not_actor}

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    config = Keyword.merge(@defaults, opts[:config] || Application.get_env(:bree, __MODULE__, []))
    state = %{name: name, config: config, last_fetch: nil}

    case config[:static_jwks] do
      nil ->
        put_keys(name, config, %{})
        schedule_refresh(config)

      jwks ->
        {:ok, keys} = parse_jwks(jwks)
        put_keys(name, config, keys)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:refresh, _from, %{config: config} = state) do
    now = System.monotonic_time(:millisecond)

    cond do
      config[:static_jwks] ->
        {:reply, {:error, :rate_limited}, state}

      state.last_fetch && now - state.last_fetch < config[:min_refetch_interval] ->
        {:reply, {:error, :rate_limited}, state}

      true ->
        {:reply, fetch_and_store(state), %{state | last_fetch: now}}
    end
  end

  @impl true
  def handle_info(:refresh, state) do
    case fetch_and_store(state) do
      :ok -> :ok
      {:error, reason} -> Logger.error("actor JWT key set refresh failed: #{inspect(reason)}")
    end

    schedule_refresh(state.config)
    {:noreply, %{state | last_fetch: System.monotonic_time(:millisecond)}}
  end

  @impl true
  def terminate(_reason, state), do: :persistent_term.erase({__MODULE__, state.name})

  defp schedule_refresh(config),
    do: Process.send_after(self(), :refresh, config[:refresh_interval])

  defp fetch_and_store(%{name: name, config: config}) do
    with {:ok, keys} <- fetch_jwks(config) do
      put_keys(name, config, keys)
      :ok
    end
  end

  defp fetch_jwks(config) do
    issuer = config[:issuer]

    with {:ok, doc} <- get_json(config, "/.well-known/openid-configuration"),
         :ok <- if(doc["issuer"] == issuer, do: :ok, else: {:error, :discovery_issuer_mismatch}),
         {:ok, path} <- path_under_issuer(doc["jwks_uri"], issuer),
         {:ok, jwks} <- get_json(config, path) do
      parse_jwks(jwks)
    end
  end

  defp path_under_issuer(uri, issuer) when is_binary(uri) do
    parsed = URI.parse(uri)
    trusted = URI.parse(issuer)

    if {parsed.scheme, parsed.host, parsed.port} == {trusted.scheme, trusted.host, trusted.port} and
         is_binary(parsed.path) do
      {:ok, parsed.path}
    else
      {:error, :jwks_uri_not_under_issuer}
    end
  end

  defp path_under_issuer(_, _), do: {:error, :jwks_uri_missing}

  defp get_json(config, path) do
    base = config[:jwks_connect_url] || config[:issuer]

    opts =
      Keyword.merge(
        [
          url: base <> path,
          retry: false,
          receive_timeout: 10_000,
          connect_options: [transport_opts: tls_opts(config)]
        ],
        config[:req_options]
      )

    case Req.get(opts) do
      {:ok, %Req.Response{status: 200, body: %{} = body}} -> {:ok, body}
      {:ok, %Req.Response{status: status}} -> {:error, {:http_status, status, path}}
      {:error, exception} -> {:error, {:unreachable, Exception.message(exception)}}
    end
  end

  defp tls_opts(config) do
    server_name = config[:server_name] || URI.parse(config[:issuer]).host

    ca =
      case config[:ca_file] do
        nil -> [cacerts: :public_key.cacerts_get()]
        file -> [cacertfile: file]
      end

    ca ++
      [
        verify: :verify_peer,
        server_name_indication: String.to_charlist(server_name),
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
  end

  defp parse_jwks(%{"keys" => keys}) when is_list(keys) do
    parsed =
      for %{"kid" => kid, "alg" => alg} = map <- keys, is_binary(kid), alg in @algs, into: %{} do
        {kid, {JOSE.JWK.from_map(map), alg}}
      end

    {:ok, parsed}
  end

  defp parse_jwks(_), do: {:error, :bad_jwks}
end
