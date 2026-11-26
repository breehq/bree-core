defmodule Bree.Runner.HTTP do
  @moduledoc """
  Reaches runners through Substrate's router over mTLS, addressing the actor with
  `ate-target-actor`. Config (`:bree, Bree.Runner`): `router_url`, `router_server_name`,
  `ca_file`, `client_cert_file` (certificate chain and key), `signing_key_file`.
  """
  @behaviour Bree.Runner

  @token_ttl 120

  @impl true
  def info(t), do: request(t, :get, "/v0/info")

  @impl true
  def put_session(t, body),
    do: request(t, :put, "/v0/session", json: body, receive_timeout: 120_000)

  @impl true
  def start_turn(t, body), do: request(t, :post, "/v0/turns", json: body)

  @impl true
  def cancel_turn(t, turn_id), do: request(t, :post, "/v0/turns/#{URI.encode(turn_id)}/cancel")

  @impl true
  def start_services(t, services),
    do: request(t, :post, "/v0/services", json: %{services: services}, receive_timeout: 180_000)

  @impl true
  def exec(t, body),
    do:
      request(t, :post, "/v0/exec",
        json: body,
        receive_timeout: (Map.get(body, :timeout_s, 600) + 30) * 1000
      )

  @impl true
  def answer_permission(t, request_id, option_id),
    do:
      request(t, :post, "/v0/permissions/#{URI.encode(request_id)}",
        json: %{option_id: option_id}
      )

  @impl true
  def stream_events(t, after_seq, wait, fun) do
    into = fn {:data, data}, {req, resp} ->
      buffer = Req.Response.get_private(resp, :ndjson, "") <> data
      {lines, [rest]} = buffer |> String.split("\n") |> Enum.split(-1)
      for line <- lines, line != "", do: fun.(Jason.decode!(line))
      {:cont, {req, Req.Response.put_private(resp, :ndjson, rest)}}
    end

    case request(t, :get, "/v0/events",
           params: [after: after_seq, wait: wait],
           receive_timeout: (wait + 15) * 1000,
           into: into
         ) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp request(target, method, path, opts \\ []) do
    {atespace, actor} = target
    config = config()

    req =
      Req.new(
        method: method,
        base_url: config[:router_url],
        url: path,
        retry: false,
        receive_timeout: 60_000,
        headers: [
          {"ate-target-actor", "#{atespace}/#{actor}"},
          {"authorization", "Bearer " <> token("#{atespace}/#{actor}", config)}
        ],
        connect_options: connect_options(config)
      )

    case Req.request(req, opts) do
      {:ok, %Req.Response{status: status, body: body} = resp} when status in 200..299 ->
        {:ok, if(is_map(body), do: body, else: resp)}

      {:ok, %Req.Response{status: status, body: body}} ->
        body = if is_map(body), do: body, else: %{}

        {:error,
         %{
           status: status,
           error: body["error"] || "http_#{status}",
           message: body["message"] || "#{method} #{path} returned #{status}"
         }}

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

    {_, token} = jwk |> JOSE.JWT.sign(%{"alg" => "EdDSA"}, claims) |> JOSE.JWS.compact()
    token
  end

  defp config, do: Application.fetch_env!(:bree, Bree.Runner)
end
