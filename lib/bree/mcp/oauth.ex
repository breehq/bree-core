defmodule Bree.MCP.OAuth do
  @moduledoc """
  OAuth 2.1 for MCP servers that act as each person (ADR 0018): discovering
  the server's authorization server (RFC 9728, then RFC 8414 or OpenID
  discovery), registering Bree as a client there when it allows dynamic
  registration (RFC 7591), and the authorization code flow with PKCE (S256)
  and the resource indicator (RFC 8707). Bree is a confidential client when
  the registration gave it a secret, else a public one.
  """

  alias Bree.MCP.{HTTP, Server}

  @timeout 15_000

  @doc """
  What the server's authorization server is and where its endpoints are:
  `{:ok, %{"issuer", "authorization_endpoint", "token_endpoint",
  "registration_endpoint", "resource", "scopes_supported"}}`.
  """
  def discover(url, www_authenticate \\ nil) do
    with {:ok, resource_meta} <- resource_metadata(url, www_authenticate),
         [issuer | _] <-
           resource_meta["authorization_servers"] || {:error, "it names no authorization server"},
         {:ok, as} <- authorization_server(issuer) do
      {:ok,
       %{
         "issuer" => as["issuer"] || issuer,
         "authorization_endpoint" => as["authorization_endpoint"],
         "token_endpoint" => as["token_endpoint"],
         "registration_endpoint" => as["registration_endpoint"],
         "resource" => resource_meta["resource"] || url,
         "scopes_supported" => resource_meta["scopes_supported"] || as["scopes_supported"] || []
       }}
    else
      {:error, _} = e -> e
      _ -> {:error, "it names no authorization server"}
    end
  end

  defp resource_metadata(url, www_authenticate) do
    uri = URI.parse(url)
    origin = "#{uri.scheme}://#{uri.authority}"
    path = if uri.path in [nil, "", "/"], do: "", else: uri.path

    candidates =
      Enum.uniq(
        List.wrap(resource_metadata_url(www_authenticate)) ++
          [
            origin <> "/.well-known/oauth-protected-resource" <> path,
            origin <> "/.well-known/oauth-protected-resource"
          ]
      )

    first_json(candidates, "it doesn't publish OAuth protected resource metadata")
  end

  defp resource_metadata_url(nil), do: nil

  defp resource_metadata_url(header) do
    case Regex.run(~r/resource_metadata="([^"]+)"/, header) do
      [_, url] -> url
      _ -> nil
    end
  end

  defp authorization_server(issuer) do
    uri = URI.parse(issuer)
    origin = "#{uri.scheme}://#{uri.authority}"
    path = if uri.path in [nil, "", "/"], do: "", else: uri.path

    first_json(
      [
        origin <> "/.well-known/oauth-authorization-server" <> path,
        origin <> "/.well-known/openid-configuration" <> path,
        issuer |> String.trim_trailing("/") |> Kernel.<>("/.well-known/openid-configuration")
      ]
      |> Enum.uniq(),
      "its authorization server #{issuer} doesn't publish its metadata"
    )
    |> case do
      {:ok, %{"authorization_endpoint" => a, "token_endpoint" => t} = m}
      when is_binary(a) and is_binary(t) ->
        if "S256" in (m["code_challenge_methods_supported"] || ["S256"]),
          do: {:ok, m},
          else: {:error, "its authorization server doesn't support PKCE with S256"}

      {:ok, _} ->
        {:error, "its authorization server's metadata has no authorization or token endpoint"}

      e ->
        e
    end
  end

  defp first_json([], why), do: {:error, why}

  defp first_json([url | rest], why) do
    case HTTP.request(:get, url, [{"accept", "application/json"}], nil, @timeout) do
      {:ok, %{status: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{} = m} -> {:ok, m}
          _ -> first_json(rest, why)
        end

      _ ->
        first_json(rest, why)
    end
  end

  @doc "Registers Bree as a client: `{:ok, client_id, client_secret | nil}`."
  def register(%{"registration_endpoint" => endpoint}, redirect_uri) when is_binary(endpoint) do
    body = %{
      client_name: "Bree",
      redirect_uris: [redirect_uri],
      grant_types: ["authorization_code", "refresh_token"],
      response_types: ["code"],
      token_endpoint_auth_method: "none",
      application_type: "web"
    }

    case HTTP.request(:post, endpoint, [{"accept", "application/json"}], {:json, body}, @timeout) do
      {:ok, %{status: s, body: b}} when s in [200, 201] ->
        case Jason.decode(b) do
          {:ok, %{"client_id" => id} = r} when is_binary(id) -> {:ok, id, r["client_secret"]}
          _ -> {:error, "its client registration answered without a client_id"}
        end

      {:ok, %{status: s}} ->
        {:error, "its client registration refused Bree (HTTP #{s})"}

      {:error, e} ->
        {:error, "its client registration failed: #{e}"}
    end
  end

  def register(_meta, _redirect_uri),
    do:
      {:error,
       "its authorization server doesn't allow dynamic client registration; register Bree there and give its client id (--client-id)"}

  @doc "A PKCE verifier and its S256 challenge."
  def pkce do
    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    {verifier, Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)}
  end

  @doc "Where the person's browser goes to authorize Bree."
  def authorize_url(%Server{oauth: o, client_id: client_id, scopes: scopes}, state, challenge) do
    query =
      [
        response_type: "code",
        client_id: client_id,
        redirect_uri: o["redirect_uri"],
        code_challenge: challenge,
        code_challenge_method: "S256",
        state: state,
        resource: o["resource"]
      ] ++ if(scopes == [], do: [], else: [scope: Enum.join(scopes, " ")])

    sep = if String.contains?(o["authorization_endpoint"], "?"), do: "&", else: "?"
    o["authorization_endpoint"] <> sep <> URI.encode_query(query)
  end

  @doc "Exchanges an authorization code: `{:ok, tokens}` or `{:error, message}`."
  def exchange(%Server{oauth: o} = server, client_secret, code, verifier) do
    token(server, client_secret,
      grant_type: "authorization_code",
      code: code,
      redirect_uri: o["redirect_uri"],
      code_verifier: verifier
    )
  end

  @doc "Renews tokens: `{:ok, tokens}`, `{:error, :expired}` when the person must link again."
  def refresh(%Server{} = server, client_secret, refresh_token) do
    case token(server, client_secret, grant_type: "refresh_token", refresh_token: refresh_token) do
      {:error, {:rejected, _}} -> {:error, :expired}
      other -> other
    end
  end

  defp token(%Server{oauth: o, client_id: client_id}, client_secret, params) do
    form =
      params ++
        [client_id: client_id, resource: o["resource"]] ++
        if(client_secret, do: [client_secret: client_secret], else: [])

    case HTTP.request(
           :post,
           o["token_endpoint"],
           [{"accept", "application/json"}],
           {:form, form},
           @timeout
         ) do
      {:ok, %{status: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{"access_token" => access} = t} when is_binary(access) ->
            {:ok,
             %{
               access: access,
               refresh: t["refresh_token"],
               access_expires_at:
                 is_integer(t["expires_in"]) &&
                   DateTime.add(DateTime.utc_now(), t["expires_in"])
             }
             |> Map.update!(:access_expires_at, &(&1 || nil))}

          _ ->
            {:error, "its token endpoint answered without an access token"}
        end

      {:ok, %{status: s, body: body}} when s in [400, 401] ->
        error =
          case Jason.decode(body) do
            {:ok, %{"error" => e}} -> e
            _ -> "HTTP #{s}"
          end

        {:error, {:rejected, error}}

      {:ok, %{status: s}} ->
        {:error, "its token endpoint answered with HTTP #{s}"}

      {:error, e} ->
        {:error, "its token endpoint failed: #{e}"}
    end
  end
end
