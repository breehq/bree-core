defmodule Bree.GitProviders.GitHub do
  @moduledoc "GitHub as a git provider (ADR 0017). The install's app is `Bree.GitProviders.GitHub.App`."
  @behaviour Bree.GitProvider

  alias Bree.GitApp
  alias Bree.GitProviders.GitHub.App

  @impl true
  def id, do: "github"

  @impl true
  def host, do: App.host()

  @impl true
  def commit_email(%{subject: id, login: login}), do: "#{id}+#{login}@users.noreply.github.com"

  @impl true
  def clone_url(%{path: path}), do: App.web_url() <> "/" <> path <> ".git"

  ## Linking a person's account: the app's user authorization

  @impl true
  def link_url(state, redirect_uri) do
    case App.get() do
      %GitApp{client_id: client_id} ->
        query =
          URI.encode_query(%{client_id: client_id, redirect_uri: redirect_uri, state: state})

        {:ok, App.web_url() <> "/login/oauth/authorize?" <> query}

      nil ->
        {:error, :not_configured}
    end
  end

  @impl true
  def link(%{"code" => code}, redirect_uri) when is_binary(code) do
    with {:ok, tokens} <- App.user_token(code: code, redirect_uri: redirect_uri),
         {:ok, user} <- App.user_get(tokens.access, "/user") do
      {:ok,
       %{
         provider: id(),
         subject: to_string(user["id"]),
         login: user["login"],
         name: user["name"],
         emails: []
       }, tokens}
    end
  end

  def link(%{"error" => error} = params, _),
    do: {:error, "GitHub said #{params["error_description"] || error}"}

  def link(_, _), do: {:error, "GitHub didn't return a code"}

  @impl true
  def refresh_user_token(refresh),
    do: App.user_token(grant_type: "refresh_token", refresh_token: refresh)

  ## Connections and repositories

  @impl true
  def connectable(user_token) do
    with %GitApp{app_id: app_id} <- App.get() || {:error, "this install has no GitHub App"},
         {:ok, %{"installations" => installations}} <-
           App.user_get(user_token, "/user/installations?per_page=100") do
      {:ok,
       for(
         %{"id" => id, "app_id" => app, "account" => %{"login" => login}} <- installations,
         to_string(app) == app_id,
         do: %{external_id: to_string(id), account: login}
       )}
    end
  end

  @impl true
  def repository(%{external_id: installation, account: account}, path) do
    with [^account, name] <- String.split(path, "/") || {:error, :not_found},
         {:ok, %{token: token}} <-
           App.installation_token(String.to_integer(installation), %{"metadata" => "read"},
             repositories: [name]
           ),
         {:ok, repo} <- App.user_get(token, "/repos/#{account}/#{name}") do
      {:ok,
       %{
         external_id: to_string(repo["id"]),
         path: repo["full_name"],
         default_branch: repo["default_branch"]
       }}
    else
      list when is_list(list) -> {:error, :not_found}
      {:error, :not_found} -> {:error, :not_found}
      {:error, "GitHub answered 422" <> _} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  @impl true
  def fetch_credential(%{external_id: installation}, %{external_id: repo_id}) do
    with {:ok, %{token: token}} <-
           App.installation_token(String.to_integer(installation), %{"contents" => "read"},
             repository_ids: [String.to_integer(repo_id)]
           ) do
      {:ok, %{username: "x-access-token", token: token}}
    end
  end

  @impl true
  def push_credential(_connection, _repo, {:user, token}),
    do: {:ok, %{username: "x-access-token", token: token}}

  def push_credential(%{external_id: installation}, %{external_id: repo_id}, :app) do
    with {:ok, %{token: token}} <-
           App.installation_token(String.to_integer(installation), %{"contents" => "write"},
             repository_ids: [String.to_integer(repo_id)]
           ) do
      {:ok, %{username: "x-access-token", token: token}}
    end
  end

  @impl true
  def open_pull_request(connection, repo, acting, attrs) do
    with {:ok, token} <- api_token(connection, repo, acting, %{"pull_requests" => "write"}),
         {:ok, %{"number" => number, "html_url" => url}} <-
           App.api_post(token, "/repos/#{repo.path}/pulls", %{
             title: attrs.title,
             body: attrs.body,
             head: attrs.head,
             base: attrs.base
           }) do
      {:ok, %{number: number, url: url}}
    end
  end

  @impl true
  def readable?(_connection, _repo, :app), do: true

  def readable?(_connection, repo, {:user, token}) do
    case App.user_get(token, "/repositories/#{repo.external_id}") do
      {:ok, %{"permissions" => %{"pull" => pull}}} -> pull == true
      {:ok, _} -> false
      {:error, :not_found} -> false
      {:error, message} -> {:error, message}
    end
  end

  @impl true
  def pull_request(connection, repo, acting, number) do
    with {:ok, token} <- api_token(connection, repo, acting, %{"pull_requests" => "read"}),
         {:ok, pr} <- App.user_get(token, "/repositories/#{repo.external_id}/pulls/#{number}") do
      {:ok,
       %{
         number: pr["number"],
         url: pr["html_url"],
         head: pr["head"]["ref"],
         same_repository: to_string(get_in(pr, ["head", "repo", "id"])) == repo.external_id,
         state: pull_request_state(pr)
       }}
    end
  end

  @impl true
  def refs_at(connection, repo, commit) do
    base = "/repositories/#{repo.external_id}/commits/#{commit}"

    with {:ok, token} <-
           api_token(connection, repo, :app, %{"contents" => "read", "pull_requests" => "read"}),
         {:ok, pulls} <- list(token, base <> "/pulls"),
         {:ok, branches} <- list(token, base <> "/branches-where-head") do
      {:ok,
       for(p <- pulls, get_in(p, ["head", "sha"]) == commit, do: "refs/pull/#{p["number"]}/head") ++
         for(%{"name" => name} <- branches, do: "refs/heads/" <> name)}
    end
  end

  defp list(token, path) do
    case App.user_get(token, path) do
      {:ok, items} when is_list(items) -> {:ok, items}
      {:ok, _} -> {:ok, []}
      {:error, :not_found} -> {:ok, []}
      {:error, message} -> {:error, message}
    end
  end

  defp pull_request_state(%{"merged" => true}), do: "merged"
  defp pull_request_state(%{"state" => "closed"}), do: "closed"
  defp pull_request_state(_pr), do: "open"

  defp api_token(_connection, _repo, {:user, token}, _permissions), do: {:ok, token}

  defp api_token(%{external_id: installation}, %{external_id: repo_id}, :app, permissions) do
    with {:ok, %{token: token}} <-
           App.installation_token(String.to_integer(installation), permissions,
             repository_ids: [String.to_integer(repo_id)]
           ),
         do: {:ok, token}
  end

  ## Webhooks

  @delivery ~r/^[0-9a-f-]{36}$/
  @event ~r/^[a-z_]{1,64}$/

  @impl true
  def verify_webhook(headers, body) do
    with {:ok, secret} <- secret(),
         {:ok, given} <- signature(header(headers, "x-hub-signature-256")),
         true <-
           Plug.Crypto.secure_compare(:crypto.mac(:hmac, :sha256, secret, body), given) ||
             {:error, :bad_signature},
         delivery when is_binary(delivery) <- header(headers, "x-github-delivery"),
         event when is_binary(event) <- header(headers, "x-github-event"),
         true <- delivery =~ @delivery and event =~ @event do
      {:ok, %{id: delivery, event: event}}
    else
      {:error, _} = error -> error
      _ -> {:error, :malformed}
    end
  end

  @impl true
  def delivered_through(%{"installation" => %{"id" => id}}) when is_integer(id),
    do: {:ok, Integer.to_string(id)}

  def delivered_through(_payload), do: :none

  @impl true
  def pushed_branch("push", %{
        "ref" => "refs/heads/" <> branch,
        "deleted" => false,
        "repository" => %{"id" => id}
      }),
      do: {:ok, %{repository: to_string(id), branch: branch}}

  def pushed_branch(_event, _payload), do: :ignore

  @impl true
  def pull_request_changed("pull_request", %{
        "action" => action,
        "number" => number,
        "repository" => %{"id" => id}
      })
      when action in ["closed", "reopened"] and is_integer(number),
      do: {:ok, %{repository: to_string(id), number: number}}

  def pull_request_changed(_event, _payload), do: :ignore

  @impl true
  def access_changed("installation", %{"action" => action}) do
    case action do
      "deleted" -> {:connection, "removed"}
      "suspend" -> {:connection, "suspended"}
      "unsuspend" -> {:connection, "active"}
      _ -> :ignore
    end
  end

  def access_changed("installation_repositories", %{
        "action" => "removed",
        "repositories_removed" => removed
      })
      when is_list(removed),
      do: {:repositories_removed, for(%{"id" => id} <- removed, do: to_string(id))}

  def access_changed(_event, _payload), do: :ignore

  defp secret do
    case App.webhook_secret() do
      {:ok, secret} -> {:ok, secret}
      {:error, _} -> {:error, :not_configured}
    end
  end

  defp signature("sha256=" <> hex) when byte_size(hex) == 64 do
    case Base.decode16(hex, case: :mixed) do
      {:ok, mac} -> {:ok, mac}
      :error -> {:error, :bad_signature}
    end
  end

  defp signature(nil), do: {:error, :unsigned}
  defp signature(_), do: {:error, :bad_signature}

  defp header(headers, name) do
    case for({^name, v} <- headers, do: v) do
      [value] -> value
      _ -> nil
    end
  end
end
