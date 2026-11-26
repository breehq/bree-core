defmodule Bree.Auth.Providers.GitHub do
  @moduledoc """
  Sign in with GitHub, through the install's GitHub App or OAuth app. GitHub's
  token is used to read the person's id, login and verified emails, then dropped.

  Config: `client_id`, `client_secret_file`, and optionally `web_url` and
  `api_url` for GitHub Enterprise Server.
  """
  @behaviour Bree.Auth.Provider

  @impl true
  def id, do: "github"
  @impl true
  def label, do: "GitHub"

  @impl true
  def enabled?, do: config()[:client_id] not in [nil, ""]

  @impl true
  def authorize_url(state, redirect_uri) do
    query =
      URI.encode_query(%{
        client_id: config()[:client_id],
        redirect_uri: redirect_uri,
        state: state,
        scope: "read:user user:email",
        allow_signup: "false"
      })

    web_url() <> "/login/oauth/authorize?" <> query
  end

  @impl true
  def identity(%{"code" => code}, redirect_uri) when is_binary(code) do
    with {:ok, token} <- exchange(code, redirect_uri),
         {:ok, user} <- get(token, "/user"),
         {:ok, emails} <- get(token, "/user/emails") do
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
    req()
    |> Req.post(
      url: web_url() <> "/login/oauth/access_token",
      headers: [accept: "application/json"],
      form: [
        client_id: config()[:client_id],
        client_secret: client_secret(),
        code: code,
        redirect_uri: redirect_uri
      ]
    )
    |> case do
      {:ok, %{status: 200, body: %{"access_token" => token}}} -> {:ok, token}
      {:ok, %{body: %{"error_description" => d}}} -> {:error, "GitHub refused the sign-in: #{d}"}
      {:ok, %{status: s}} -> {:error, "GitHub answered #{s} to the code exchange"}
      {:error, e} -> {:error, "couldn't reach GitHub: #{Exception.message(e)}"}
    end
  end

  defp get(token, path) do
    req()
    |> Req.get(
      url: api_url() <> path,
      headers: [authorization: "Bearer " <> token, accept: "application/vnd.github+json"]
    )
    |> case do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: s}} -> {:error, "GitHub answered #{s} for #{path}"}
      {:error, e} -> {:error, "couldn't reach GitHub: #{Exception.message(e)}"}
    end
  end

  defp client_secret do
    path = config()[:client_secret_file] || raise "GitHub sign-in needs :client_secret_file"
    path |> File.read!() |> String.trim()
  end

  defp req, do: Req.new([retry: false, receive_timeout: 15_000] ++ (config()[:req_options] || []))
  defp web_url, do: config()[:web_url] || "https://github.com"
  defp api_url, do: config()[:api_url] || "https://api.github.com"
  defp config, do: Application.get_env(:bree, __MODULE__, [])
end
