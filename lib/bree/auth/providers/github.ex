defmodule Bree.Auth.Providers.GitHub do
  @moduledoc """
  Sign in with GitHub, through the install's GitHub App (ADR 0011). GitHub's
  token is used to read the person's id, login and verified emails, then dropped.
  Offered once the install has its app.
  """
  @behaviour Bree.Auth.Provider

  alias Bree.GitApp
  alias Bree.GitProviders.GitHub.App

  @impl true
  def id, do: "github"
  @impl true
  def label, do: "GitHub"

  @impl true
  def enabled?, do: App.get() != nil

  @impl true
  def authorize_url(state, redirect_uri) do
    %GitApp{client_id: client_id} = App.get()

    query =
      URI.encode_query(%{
        client_id: client_id,
        redirect_uri: redirect_uri,
        state: state,
        scope: "read:user user:email",
        allow_signup: "false"
      })

    App.web_url() <> "/login/oauth/authorize?" <> query
  end

  @impl true
  def identity(%{"code" => code}, redirect_uri) when is_binary(code) do
    with {:ok, token} <- exchange(code, redirect_uri),
         {:ok, user} <- get(token, "/user"),
         {:ok, emails} <- emails(token) do
      {:ok,
       %{
         provider: id(),
         subject: to_string(user["id"]),
         login: user["login"],
         name: user["name"],
         emails: for(%{"verified" => true, "email" => e} <- emails, do: e)
       }}
    end
  end

  def identity(%{"error" => error} = params, _),
    do: {:error, "GitHub said #{params["error_description"] || error}"}

  def identity(_, _), do: {:error, "GitHub didn't return a code"}

  defp exchange(code, redirect_uri) do
    with %GitApp{client_id: client_id} <- App.get() || {:error, "this install has no GitHub App"},
         {:ok, secret} <- client_secret() do
      req()
      |> Req.post(
        url: App.web_url() <> "/login/oauth/access_token",
        headers: [accept: "application/json"],
        form: [
          client_id: client_id,
          client_secret: secret,
          code: code,
          redirect_uri: redirect_uri
        ]
      )
      |> token()
    end
  end

  defp client_secret do
    case App.client_secret() do
      {:ok, secret} -> {:ok, secret}
      {:error, e} -> {:error, "the install's GitHub App has no usable client secret (#{e})"}
    end
  end

  defp token(response) do
    case response do
      {:ok, %{status: 200, body: %{"access_token" => token}}} -> {:ok, token}
      {:ok, %{body: %{"error_description" => d}}} -> {:error, "GitHub refused the sign-in: #{d}"}
      {:ok, %{status: s}} -> {:error, "GitHub answered #{s} to the code exchange"}
      {:error, e} -> {:error, "couldn't reach GitHub: #{Exception.message(e)}"}
    end
  end

  # A manifest can't ask for account permissions, so an app reads emails only once
  # its owner grants "Email addresses" in its settings.
  defp emails(token) do
    case get(token, "/user/emails") do
      {:error, {:status, s}} when s in [403, 404] ->
        {:error,
         "GitHub didn't let Bree read your email addresses. The app's owner grants it at " <>
           App.settings_url(App.get()) <>
           "/permissions: under Account permissions, set Email addresses to Read-only and save. Then sign in again."}

      {:error, {:status, s}} ->
        {:error, "GitHub answered #{s} for /user/emails"}

      other ->
        other
    end
  end

  defp get(token, path) do
    req()
    |> Req.get(
      url: App.api_url() <> path,
      headers: [authorization: "Bearer " <> token, accept: "application/vnd.github+json"]
    )
    |> case do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: s}} when path == "/user/emails" -> {:error, {:status, s}}
      {:ok, %{status: s}} -> {:error, "GitHub answered #{s} for #{path}"}
      {:error, e} -> {:error, "couldn't reach GitHub: #{Exception.message(e)}"}
    end
  end

  defp req, do: Req.new([retry: false, receive_timeout: 15_000] ++ (config()[:req_options] || []))
  defp config, do: Application.get_env(:bree, __MODULE__, [])
end
