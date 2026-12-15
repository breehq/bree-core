defmodule Bree.GitProviders.GitHub.App do
  @moduledoc """
  The install's GitHub App (ADR 0017), created through GitHub's manifest flow:
  an instance admin, or on a fresh install the holder of the setup code, posts
  the manifest to GitHub, GitHub creates the app and
  redirects back with a one-time code, and the core exchanges the code for the
  app's credentials. The private key, client secret and webhook secret are
  instance secrets; nothing else holds them.

  Config (`Bree.GitProviders.GitHub`): `web_url` and `api_url` for GitHub
  Enterprise Server, `req_options` for tests.
  """
  require Logger
  alias Bree.{Audit, GitApp, InstanceSecrets, Repo}

  @owner ~r/^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$/
  @code ~r/^[A-Za-z0-9_-]{1,128}$/
  @name ~r/^[A-Za-z0-9][A-Za-z0-9 ._-]{0,33}$/

  # The superset extensions may be granted (ADR 0030): each extension's token is narrowed to its own.
  @permissions %{
    "contents" => "write",
    "pull_requests" => "write",
    "issues" => "write",
    "metadata" => "read",
    "checks" => "write",
    "statuses" => "write",
    "actions" => "read"
  }
  @events ~w(issue_comment issues pull_request pull_request_review pull_request_review_comment push
             check_suite check_run status workflow_run)

  def get, do: Repo.system(fn -> Repo.get_by(GitApp, provider: "github", host: host()) end)

  @doc "Where the manifest is posted: the owner's app settings, an organization's or the person's own."
  @spec new_app_url(String.t() | nil, String.t()) :: {:ok, String.t()} | {:error, :invalid_owner}
  def new_app_url(owner, state) do
    query = "?" <> URI.encode_query(%{state: state})

    cond do
      owner in [nil, ""] -> {:ok, web_url() <> "/settings/apps/new" <> query}
      owner =~ @owner -> {:ok, web_url() <> "/organizations/#{owner}/settings/apps/new" <> query}
      true -> {:error, :invalid_owner}
    end
  end

  @doc "The manifest for an app reached at `base_url`, receiving webhooks at `webhook_url`."
  @spec manifest(String.t(), String.t(), String.t()) :: {:ok, map} | {:error, :invalid_name}
  def manifest(name, base_url, webhook_url) do
    if name =~ @name do
      manifest = %{
        name: name,
        url: base_url,
        redirect_url: base_url <> "/git/github/app/created",
        callback_urls: [base_url <> "/auth/github/callback", base_url <> "/link/github/callback"],
        public: false,
        request_oauth_on_install: false,
        default_permissions: @permissions
      }

      # GitHub refuses a webhook it can't reach, so an install on a private address goes without.
      if public?(webhook_url),
        do:
          {:ok,
           Map.merge(manifest, %{
             hook_attributes: %{url: webhook_url, active: true},
             default_events: @events
           })},
        else: {:ok, manifest}
    else
      {:error, :invalid_name}
    end
  end

  @doc "The app's settings on GitHub, under its owner's account or organization."
  def settings_url(%GitApp{owner_type: "Organization", owner: owner, slug: slug}),
    do: web_url() <> "/organizations/#{owner}/settings/apps/#{slug}"

  def settings_url(%GitApp{slug: slug}), do: web_url() <> "/settings/apps/#{slug}"

  @doc "Whether GitHub can deliver to `url`: not a loopback, private or link-local address, nor a local name."
  def public?(url) do
    host = URI.parse(url).host || ""

    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, ip} ->
        not private_ip?(ip)

      {:error, _} ->
        host != "" and host != "localhost" and
          not String.ends_with?(host, [".localhost", ".local", ".internal"])
    end
  end

  defp private_ip?({10, _, _, _}), do: true
  defp private_ip?({127, _, _, _}), do: true
  defp private_ip?({169, 254, _, _}), do: true
  defp private_ip?({172, b, _, _}) when b in 16..31, do: true
  defp private_ip?({192, 168, _, _}), do: true
  defp private_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true

  defp private_ip?({a, _, _, _, _, _, _, _}) when a in 0xFC00..0xFDFF or a in 0xFE80..0xFEBF,
    do: true

  defp private_ip?(_), do: false

  @doc "Exchanges the manifest flow's code for the app's credentials, and keeps them."
  @spec complete(String.t(), Ecto.UUID.t() | nil) ::
          {:ok, GitApp.t()} | {:error, :exists | :invalid_code | String.t()}
  def complete(code, user_id) do
    cond do
      not (is_binary(code) and code =~ @code) ->
        {:error, :invalid_code}

      get() != nil ->
        {:error, :exists}

      true ->
        with {:ok, body} <- convert(code), {:ok, app} <- keep(body, user_id) do
          redeliver_later()
          {:ok, app}
        end
    end
  end

  # GitHub pings the webhook as it creates the app, before Bree holds its secret.
  defp redeliver_later do
    case Keyword.get(config(), :redeliver_after_ms, 15_000) do
      nil ->
        :ok

      ms ->
        Task.Supervisor.start_child(Bree.Background, fn ->
          Process.sleep(ms)
          redeliver_failed()
        end)
    end
  end

  @doc """
  Points the app's webhook at `url` with a new secret, which Bree keeps. For an
  app created without a webhook, or to move or rotate one. GitHub's API can't
  turn a webhook on or subscribe it to events, so the answer says which events
  are missing; the app's settings page does the rest.
  """
  @spec set_webhook(Ecto.UUID.t(), String.t()) ::
          {:ok, %{url: String.t(), missing_events: [String.t()], settings_url: String.t()}}
          | {:error, :no_app | :private_url | String.t()}
  def set_webhook(user_id, url) do
    cond do
      get() == nil ->
        {:error, :no_app}

      not public?(url) ->
        {:error, :private_url}

      true ->
        secret = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
        config = %{url: url, secret: secret, content_type: "json", insecure_ssl: "0"}

        with {:ok, _} <- app_request(:patch, "/app/hook/config", config),
             :ok <- InstanceSecrets.put(secret_name("webhook_secret"), secret, user_id),
             {:ok, %{} = app_info} <- app_get("/app") do
          app = get()

          Repo.system(fn ->
            Audit.record!(nil, "git_app.webhook_set",
              user_id: user_id,
              subject: app,
              data: %{provider: "github", slug: app.slug, url: url}
            )
          end)

          Logger.info("GitHub App #{app.slug} webhook set to #{url}", git_app: app.slug)
          redeliver_later()

          {:ok,
           %{
             url: url,
             missing_events: @events -- (app_info["events"] || []),
             settings_url: settings_url(app)
           }}
        end
    end
  end

  @doc "Asks GitHub to redeliver the app's recent webhook deliveries that Bree refused."
  def redeliver_failed do
    with {:ok, deliveries} <- app_get("/app/hook/deliveries?per_page=20") do
      failed =
        Enum.filter(deliveries, &(not &1["redelivery"] and &1["status_code"] not in 200..299))

      for d <- failed do
        case app_request(:post, "/app/hook/deliveries/#{d["id"]}/attempts") do
          {:ok, _} ->
            Logger.info("webhook delivery #{d["guid"]} (#{d["event"]}) redelivered",
              event: d["event"]
            )

          {:error, e} ->
            Logger.warning("couldn't redeliver webhook delivery #{d["guid"]}: #{inspect(e)}")
        end
      end

      {:ok, length(failed)}
    else
      {:error, e} = error ->
        Logger.warning("couldn't list the app's webhook deliveries: #{inspect(e)}")
        error
    end
  end

  defp convert(code) do
    req()
    |> Req.post(
      url: api_url() <> "/app-manifests/#{code}/conversions",
      headers: [accept: "application/vnd.github+json"]
    )
    |> case do
      {:ok, %{status: 201, body: %{"id" => _} = body}} -> {:ok, body}
      {:ok, %{status: s}} -> {:error, "GitHub answered #{s} to the manifest code"}
      {:error, e} -> {:error, "couldn't reach GitHub: #{Exception.message(e)}"}
    end
  end

  defp keep(body, user_id) do
    secrets = %{"private_key" => body["pem"], "client_secret" => body["client_secret"]}

    # An app made without a webhook has no webhook secret, and every delivery is refused.
    secrets =
      if present?(body["webhook_secret"]),
        do: Map.put(secrets, "webhook_secret", body["webhook_secret"]),
        else: secrets

    if not Enum.all?(Map.values(secrets), &present?/1) do
      {:error, "GitHub's answer is missing the app's private key or client secret"}
    else
      Repo.system(fn ->
        Repo.transact(fn ->
          app =
            Repo.insert!(%GitApp{
              provider: "github",
              host: host(),
              app_id: to_string(body["id"]),
              slug: body["slug"],
              name: body["name"],
              client_id: body["client_id"],
              owner: get_in(body, ["owner", "login"]),
              owner_type: get_in(body, ["owner", "type"]),
              html_url: body["html_url"],
              created_by_id: user_id
            })

          for {name, value} <- secrets,
              do: :ok = InstanceSecrets.put(secret_name(name), value, user_id)

          Audit.record!(nil, "git_app.created",
            user_id: user_id,
            subject: app,
            data: %{provider: "github", host: app.host, slug: app.slug, owner: app.owner}
          )

          Logger.info("GitHub App #{app.slug} created for #{app.owner}", git_app: app.slug)
          {:ok, app}
        end)
      end)
    end
  end

  defp present?(v), do: is_binary(v) and v != ""

  @doc "A short-lived JWT that authenticates as the app itself, signed with its private key."
  @spec jwt() :: {:ok, String.t()} | {:error, :not_configured}
  def jwt do
    with %GitApp{client_id: client_id} <- get(),
         {:ok, pem} <- InstanceSecrets.reveal(secret_name("private_key")) do
      now = System.system_time(:second)
      jwk = JOSE.JWK.from_pem(pem)
      claims = %{"iat" => now - 60, "exp" => now + 540, "iss" => client_id}
      {_, token} = jwk |> JOSE.JWT.sign(%{"alg" => "RS256"}, claims) |> JOSE.JWS.compact()
      {:ok, token}
    else
      _ -> {:error, :not_configured}
    end
  end

  @doc "The app's installations: the accounts that installed it."
  def installations, do: app_get("/app/installations")

  def installation(id) when is_integer(id), do: app_get("/app/installations/#{id}")

  @doc """
  An installation token with `permissions`, such as `%{"contents" => "read"}`,
  narrowed to `repository_ids:` or `repositories:` (names). It lasts an hour.
  """
  @spec installation_token(integer, map, keyword) ::
          {:ok, %{token: String.t(), expires_at: String.t()}} | {:error, term}
  def installation_token(installation_id, permissions, narrow)
      when is_integer(installation_id) and map_size(permissions) > 0 do
    scope =
      case narrow do
        [repository_ids: [_ | _] = ids] -> %{repository_ids: ids}
        [repositories: [_ | _] = names] -> %{repositories: names}
      end

    with {:ok, jwt} <- jwt() do
      req()
      |> Req.post(
        url: api_url() <> "/app/installations/#{installation_id}/access_tokens",
        headers: [authorization: "Bearer " <> jwt, accept: "application/vnd.github+json"],
        json: Map.put(scope, :permissions, permissions)
      )
      |> case do
        {:ok, %{status: 201, body: %{"token" => t, "expires_at" => e}}} ->
          {:ok, %{token: t, expires_at: e}}

        {:ok, %{status: s, body: body}} ->
          {:error, "GitHub answered #{s} to an installation token: #{message(body)}"}

        {:error, e} ->
          {:error, "couldn't reach GitHub: #{Exception.message(e)}"}
      end
    end
  end

  @doc "Exchanges a user authorization code, or a refresh token, for the person's tokens."
  @spec user_token(keyword) ::
          {:ok, Bree.Git.UserTokens.tokens()} | {:error, :expired | String.t()}
  def user_token(params) do
    with %GitApp{client_id: client_id} <- get() || {:error, "this install has no GitHub App"},
         {:ok, secret} <- client_secret() do
      req()
      |> Req.post(
        url: web_url() <> "/login/oauth/access_token",
        headers: [accept: "application/json"],
        form: [client_id: client_id, client_secret: secret] ++ params
      )
      |> case do
        {:ok, %{status: 200, body: %{"access_token" => access} = body}} ->
          {:ok,
           %{
             access: access,
             access_expires_at: expires(body["expires_in"]),
             refresh: body["refresh_token"],
             refresh_expires_at: expires(body["refresh_token_expires_in"])
           }}

        {:ok, %{body: %{"error" => "bad_refresh_token"}}} ->
          {:error, :expired}

        {:ok, %{body: %{"error_description" => d}}} ->
          {:error, "GitHub refused: #{d}"}

        {:ok, %{status: s}} ->
          {:error, "GitHub answered #{s} to the token exchange"}

        {:error, e} ->
          {:error, "couldn't reach GitHub: #{Exception.message(e)}"}
      end
    else
      {:error, :not_found} ->
        {:error, "this install's GitHub App has no client secret"}

      {:error, :undecryptable} ->
        {:error, "this install's GitHub App client secret doesn't decrypt"}

      {:error, _} = error ->
        error
    end
  end

  defp expires(seconds) when is_integer(seconds), do: DateTime.add(DateTime.utc_now(), seconds)
  defp expires(_), do: nil

  @doc "A GET with a user or installation token."
  def user_get(token, path) do
    req()
    |> Req.get(
      url: api_url() <> path,
      headers: [authorization: "Bearer " <> token, accept: "application/vnd.github+json"]
    )
    |> case do
      {:ok, %{status: 200, body: body}} ->
        {:ok, body}

      {:ok, %{status: 404}} ->
        {:error, :not_found}

      {:ok, %{status: s, body: body}} ->
        {:error, "GitHub answered #{s} for #{path}: #{message(body)}"}

      {:error, e} ->
        {:error, "couldn't reach GitHub: #{Exception.message(e)}"}
    end
  end

  defp app_get(path), do: app_request(:get, path)

  defp app_request(method, path, body \\ nil) do
    with {:ok, jwt} <- jwt() do
      req()
      |> Req.request(
        [
          method: method,
          url: api_url() <> path,
          headers: [authorization: "Bearer " <> jwt, accept: "application/vnd.github+json"]
        ] ++ if(body, do: [json: body], else: [])
      )
      |> case do
        {:ok, %{status: s, body: body}} when s in 200..202 ->
          {:ok, body}

        {:ok, %{status: 404}} ->
          {:error, :not_found}

        {:ok, %{status: s, body: body}} ->
          {:error, "GitHub answered #{s} for #{path}: #{message(body)}"}

        {:error, e} ->
          {:error, "couldn't reach GitHub: #{Exception.message(e)}"}
      end
    end
  end

  @doc "A POST with a user or installation token."
  def api_post(token, path, body) do
    req()
    |> Req.post(
      url: api_url() <> path,
      json: body,
      headers: [authorization: "Bearer " <> token, accept: "application/vnd.github+json"]
    )
    |> case do
      {:ok, %{status: s, body: body}} when s in [200, 201] ->
        {:ok, body}

      {:ok, %{status: s, body: body}} ->
        {:error, "GitHub answered #{s}: #{message(body)}#{errors(body)}"}

      {:error, e} ->
        {:error, "couldn't reach GitHub: #{Exception.message(e)}"}
    end
  end

  @doc """
  A request with a user or installation token: `{:ok, body, headers}` for
  any 2xx, `{:error, :not_found}` for 404, else `{:error, message}`.
  """
  def api(method, token, path, body \\ nil) do
    req()
    |> Req.request(
      [
        method: method,
        url: api_url() <> path,
        headers: [authorization: "Bearer " <> token, accept: "application/vnd.github+json"]
      ] ++ if(body, do: [json: body], else: [])
    )
    |> case do
      {:ok, %{status: s, body: body, headers: headers}} when s in 200..299 ->
        {:ok, body, headers}

      {:ok, %{status: 404}} ->
        {:error, :not_found}

      {:ok, %{status: s, body: body}} ->
        {:error,
         "GitHub answered #{s} for #{method |> to_string() |> String.upcase()} #{path}: #{message(body)}#{errors(body)}"}

      {:error, e} ->
        {:error, "couldn't reach GitHub: #{Exception.message(e)}"}
    end
  end

  defp errors(%{"errors" => [_ | _] = errors}),
    do: " (" <> Enum.map_join(errors, "; ", &(&1["message"] || inspect(&1))) <> ")"

  defp errors(_), do: ""

  defp message(%{"message" => m}), do: m
  defp message(_), do: "no message"

  @spec webhook_secret() :: {:ok, binary} | {:error, :not_found | :undecryptable}
  def client_secret, do: InstanceSecrets.reveal(secret_name("client_secret"))
  def webhook_secret, do: InstanceSecrets.reveal(secret_name("webhook_secret"))

  defp secret_name(name), do: "git.github.#{host()}.#{name}"

  def host, do: URI.parse(web_url()).host

  defp req, do: Req.new([retry: false, receive_timeout: 15_000] ++ (config()[:req_options] || []))
  def web_url, do: config()[:web_url] || "https://github.com"
  def api_url, do: config()[:api_url] || "https://api.github.com"
  defp config, do: Application.get_env(:bree, Bree.GitProviders.GitHub, [])
end
