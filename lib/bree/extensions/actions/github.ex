defmodule Bree.Extensions.Actions.GitHub do
  @moduledoc """
  `github.request`: GitHub's REST API for an extension, with an installation
  token the core mints narrowed to the request's repository and the
  extension's approved permissions, so GitHub enforces the scope too. Only
  repository paths of granted, connected repositories. GraphQL, git data,
  contents writes and repository administration are refused: code changes
  go through tasks and the git gateway.
  """

  alias Bree.{Git, Repo}
  alias Bree.Git.Repository
  alias Bree.GitProviders.GitHub.App
  alias Bree.Extensions.Actions.Origins

  @methods ~w(GET POST PATCH PUT DELETE)
  @path ~r{^/repos/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)(/[A-Za-z0-9_.\-/%]*)?(\?[^#\s]*)?$}
  # Write families an extension may use, and the permission each needs.
  @writes [
    {~r{^/pulls$}, "pull_requests"},
    {~r{^/pulls/\d+$}, "pull_requests"},
    {~r{^/pulls/\d+/reviews(/\d+(/(events|dismissals))?)?$}, "pull_requests"},
    {~r{^/pulls/\d+/comments(/\d+/replies)?$}, "pull_requests"},
    {~r{^/pulls/comments/\d+$}, "pull_requests"},
    {~r{^/pulls/\d+/requested_reviewers$}, "pull_requests"},
    {~r{^/pulls/\d+/merge$}, "merge"},
    {~r{^/issues$}, "issues"},
    {~r{^/issues/\d+$}, "issues"},
    {~r{^/issues/\d+/comments$}, "issues"},
    {~r{^/issues/comments/\d+$}, "issues"},
    {~r{^/issues/\d+/labels(/[^/]+)?$}, "issues"},
    {~r{^/issues/\d+/assignees$}, "issues"},
    {~r{^/issues/\d+/reactions$}, "issues"},
    {~r{^/issues/comments/\d+/reactions$}, "issues"},
    {~r{^/check-runs(/\d+)?$}, "checks"},
    {~r"^/statuses/[0-9a-f]{40}$", "statuses"}
  ]
  @refused_reads [
    ~r{^/hooks},
    ~r{^/keys},
    ~r{^/actions/secrets},
    ~r{^/environments/[^/]+/secrets},
    ~r{^/collaborators},
    ~r{^/invitations}
  ]

  def request(ctx, args, seq) do
    method = String.upcase(args["method"] || "GET")
    path = args["path"]

    with :ok <- check(method in @methods, "method is one of #{Enum.join(@methods, ", ")}"),
         {:ok, owner, name, rest} <- parse(path),
         repo_path = owner <> "/" <> name,
         :ok <- granted(ctx, repo_path),
         {:ok, repo} <- connected(ctx, repo_path),
         {:ok, permissions} <- permissions(ctx, method, rest),
         {:ok, token} <- token(repo, permissions) do
      send_request(ctx, repo, token, method, path, args, seq)
    end
  end

  defp parse(path) when is_binary(path) do
    case Regex.run(@path, path) do
      [_, owner, name | rest] ->
        rest_path = Enum.at(rest, 0) || ""

        if String.contains?(path, "..") or String.contains?(path, "%2e") or
             String.contains?(path, "%2E"),
           do: {:error, "invalid", "path must not contain dot segments"},
           else: {:ok, owner, name, rest_path}

      nil ->
        {:error, "denied",
         "only /repos/{owner}/{repo}/... paths are available; GraphQL and other APIs aren't"}
    end
  end

  defp parse(_), do: {:error, "invalid", "path is required"}

  defp granted(ctx, repo_path) do
    case ctx.version.permissions["repositories"] do
      "all" ->
        :ok

      list ->
        if repo_path in list,
          do: :ok,
          else: {:error, "denied", "#{repo_path} isn't among the extension's repositories"}
    end
  end

  defp connected(ctx, repo_path) do
    case Git.get_repository(ctx.org_id, repo_path) do
      {:ok, %Repository{provider: "github"} = repo} -> {:ok, repo}
      {:ok, _} -> {:error, "denied", "#{repo_path} isn't a GitHub repository"}
      _ -> {:error, "not_found", "#{repo_path} isn't connected to Bree"}
    end
  end

  # The token's permissions: what the extension was granted, plus what this write needs.
  defp permissions(ctx, method, rest) do
    granted = ctx.version.permissions["github"]

    reads =
      granted
      |> Map.delete("merge")
      |> Map.new(fn {perm, _} -> {perm, "read"} end)
      |> Map.put("metadata", "read")

    cond do
      method == "GET" ->
        if Enum.any?(@refused_reads, &Regex.match?(&1, rest)),
          do: {:error, "denied", "#{rest} isn't available to extensions"},
          else: {:ok, reads}

      true ->
        case Enum.find(@writes, fn {re, _} ->
               Regex.match?(re, String.replace(rest, ~r/\?.*$/, ""))
             end) do
          nil ->
            {:error, "denied", "#{method} #{rest} isn't available to extensions"}

          {_, "merge"} ->
            if granted["merge"] == "write",
              do: {:ok, Map.merge(reads, %{"contents" => "write", "pull_requests" => "write"})},
              else: {:error, "denied", "merging needs the github merge permission"}

          {_, perm} ->
            if granted[perm] == "write",
              do: {:ok, Map.put(reads, perm, "write")},
              else: {:error, "denied", "#{method} #{rest} needs github #{perm}: write"}
        end
    end
  end

  defp token(%Repository{} = repo, permissions) do
    installation =
      Repo.get!(Bree.Git.Connection, repo.connection_id).external_id |> String.to_integer()

    repo_id = String.to_integer(repo.external_id)

    Bree.Extensions.TokenCache.fetch({installation, repo_id, Enum.sort(permissions)}, fn ->
      case App.installation_token(installation, permissions, repository_ids: [repo_id]) do
        {:ok, %{token: t, expires_at: e}} ->
          {:ok, t, expires(e)}

        {:error, message} ->
          {:error, message}
      end
    end)
    |> case do
      {:ok, token} -> {:ok, token}
      {:error, message} -> {:error, "failed", "couldn't get a GitHub token: #{inspect(message)}"}
    end
  end

  defp expires(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> DateTime.add(dt, -300, :second)
      _ -> DateTime.add(DateTime.utc_now(), 1800, :second)
    end
  end

  defp send_request(ctx, repo, token, method, path, args, seq) do
    req =
      Req.new(
        [
          method: method |> String.downcase() |> String.to_existing_atom(),
          url: App.api_url() <> path,
          headers: [
            authorization: "Bearer " <> token,
            accept: args["accept"] || "application/vnd.github+json",
            "x-github-api-version": "2022-11-28"
          ],
          retry: false,
          redirect: false,
          receive_timeout: 20_000
        ] ++
          body(args) ++
          (Application.get_env(:bree, Bree.GitProviders.GitHub, [])[:req_options] || [])
      )

    case Req.request(req) do
      {:ok, %{status: status, body: body} = resp} ->
        if status in 200..299 and method != "GET",
          do: Origins.record_github(ctx, repo, path, body, seq)

        if method != "GET", do: audit(ctx, repo, method, path, status)

        if status in 200..299 do
          {:ok, %{"status" => status, "headers" => headers(resp), "body" => body}}
        else
          {:error, "failed", "GitHub answered #{method} #{path} with #{status}",
           %{"status" => status, "body" => body}}
        end

      {:error, e} ->
        {:error, "failed", "GitHub couldn't be reached: #{Exception.message(e)}"}
    end
  end

  defp body(%{"body" => b}) when is_map(b) or is_list(b), do: [json: b]
  defp body(_), do: []

  defp headers(resp) do
    for name <- ~w(link etag x-ratelimit-remaining x-ratelimit-reset location),
        [v | _] <- [Req.Response.get_header(resp, name)],
        into: %{},
        do: {name, v}
  end

  defp audit(ctx, repo, method, path, status) do
    Bree.Audit.record!(ctx.org_id, "extension.github",
      principal_id: Bree.Extensions.Actions.attributed(ctx),
      subject: ctx.actor,
      outcome: if(status in 200..299, do: "ok", else: "error"),
      data: %{
        extension: ctx.extension.name,
        repository: repo.path,
        method: method,
        path: path,
        status: status
      }
    )
  end

  defp check(true, _), do: :ok
  defp check(_, m), do: {:error, "invalid", m}
end
