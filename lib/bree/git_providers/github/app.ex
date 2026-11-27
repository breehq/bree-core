defmodule Bree.GitProviders.GitHub.App do
  @moduledoc """
  The install's GitHub App (ADR 0017), created through GitHub's manifest flow:
  an instance admin posts the manifest to GitHub, GitHub creates the app and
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

  @permissions %{
    "contents" => "write",
    "pull_requests" => "write",
    "issues" => "write",
    "metadata" => "read"
  }
  @events ~w(issue_comment issues pull_request pull_request_review pull_request_review_comment push)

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
      {:ok,
       %{
         name: name,
         url: base_url,
         hook_attributes: %{url: webhook_url, active: true},
         redirect_url: base_url <> "/git/github/app/created",
         callback_urls: [base_url <> "/auth/github/callback"],
         public: false,
         request_oauth_on_install: false,
         default_permissions: @permissions,
         default_events: @events
       }}
    else
      {:error, :invalid_name}
    end
  end

  @doc "Exchanges the manifest flow's code for the app's credentials, and keeps them."
  @spec complete(String.t(), Ecto.UUID.t()) ::
          {:ok, GitApp.t()} | {:error, :exists | :invalid_code | String.t()}
  def complete(code, user_id) do
    cond do
      not (is_binary(code) and code =~ @code) -> {:error, :invalid_code}
      get() != nil -> {:error, :exists}
      true -> with {:ok, body} <- convert(code), do: keep(body, user_id)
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
    secrets = %{
      "private_key" => body["pem"],
      "client_secret" => body["client_secret"],
      "webhook_secret" => body["webhook_secret"]
    }

    if Enum.any?(secrets, fn {_, v} -> not (is_binary(v) and v != "") end) do
      {:error,
       "GitHub's answer is missing the app's private key, client secret or webhook secret"}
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

  @spec webhook_secret() :: {:ok, binary} | {:error, :not_found | :undecryptable}
  def webhook_secret, do: InstanceSecrets.reveal(secret_name("webhook_secret"))

  defp secret_name(name), do: "git.github.#{host()}.#{name}"

  def host, do: URI.parse(web_url()).host

  defp req, do: Req.new([retry: false, receive_timeout: 15_000] ++ (config()[:req_options] || []))
  def web_url, do: config()[:web_url] || "https://github.com"
  defp api_url, do: config()[:api_url] || "https://api.github.com"
  defp config, do: Application.get_env(:bree, Bree.GitProviders.GitHub, [])
end
