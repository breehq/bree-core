defmodule Bree.Golden.FakeGitHub do
  @moduledoc """
  GitHub for golden tests (ADR 0030), over HTTP so every node reaches the
  same one: installation tokens, the repositories acme/api (555) and
  acme/web (556), pull requests with their files, reviews, comments,
  requested reviewers, merges and check suites. It records every call, and
  `webhook/3` sends a signed delivery to a core node's webhook listener the
  way GitHub would, so a test says "CI passed on PR 42" and extensions hear
  it as they would in production.
  """
  @behaviour Plug
  import Plug.Conn

  @installation 7
  @repos %{"acme/api" => 555, "acme/web" => 556}

  def start do
    {:ok, _} =
      Agent.start_link(
        fn ->
          %{
            calls: [],
            next_id: 1000,
            pulls: %{},
            reviews: %{},
            readers: MapSet.new(),
            writers: MapSet.new()
          }
        end,
        name: __MODULE__
      )

    {:ok, server} =
      Bandit.start_link(plug: __MODULE__, port: 0, ip: {127, 0, 0, 1}, startup_log: false)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end

  @doc "Every call so far, `{method, path, body}`, oldest first."
  def calls, do: Agent.get(__MODULE__, & &1.calls)

  @doc "Calls matching a method and a path regex, as `{path, body}`."
  def calls(method, path_re),
    do: for({^method, path, body} <- calls(), path =~ path_re, do: {path, body})

  @doc "Lets `login`'s linked token read (and, with `write: true`, push to) the repositories."
  def grant(login, opts \\ []) do
    Agent.update(__MODULE__, fn s ->
      s = %{s | readers: MapSet.put(s.readers, login)}
      if opts[:write], do: %{s | writers: MapSet.put(s.writers, login)}, else: s
    end)
  end

  @doc "Opens a pull request, in acme/api unless `repository` says otherwise. Returns its payload."
  def open_pull(number, attrs \\ %{}) do
    {path, attrs} = Map.pop(attrs, "repository", "acme/api")
    id = @repos[path]

    pull =
      Map.merge(
        %{
          "id" => 90_000 + number,
          "number" => number,
          "state" => "open",
          "draft" => false,
          "merged" => false,
          "title" => "Change #{number}",
          "body" => "",
          "user" => %{"login" => "ada", "type" => "User"},
          "head" => %{
            "sha" => sha(number, 1),
            "ref" => "feature-#{number}",
            "repo" => %{"id" => id}
          },
          "base" => %{"ref" => "main", "repo" => %{"id" => id, "full_name" => path}},
          "html_url" => "https://github.com/#{path}/pull/#{number}",
          "additions" => 10,
          "deletions" => 2,
          "labels" => [],
          "files" => [
            %{
              "filename" => "lib/app.ex",
              "additions" => 10,
              "deletions" => 2,
              "patch" => "+ change"
            }
          ]
        },
        attrs
      )

    Agent.update(__MODULE__, &put_in(&1, [:pulls, number], pull))
    pull
  end

  def pull(number), do: Agent.get(__MODULE__, &get_in(&1, [:pulls, number]))

  def update_pull(number, fun),
    do: Agent.update(__MODULE__, &update_in(&1, [:pulls, number], fun))

  @doc "A head commit sha for a pull request's `n`th push."
  def sha(number, n), do: :crypto.hash(:sha, "#{number}:#{n}") |> Base.encode16(case: :lower)

  @doc "The reviews posted on a pull request."
  def reviews(number), do: Agent.get(__MODULE__, &Map.get(&1.reviews, number, []))

  ## Webhooks

  @doc """
  Sends `event` with `payload` to the core's webhook listener at `url`,
  signed with the app's webhook secret. Returns the HTTP status.
  """
  def webhook(url, event, payload) do
    body =
      payload
      |> Map.put_new("repository", repository("acme/api"))
      |> Map.put_new("installation", %{"id" => @installation})
      |> Map.put_new("sender", %{"login" => "ada", "type" => "User"})
      |> Jason.encode!()

    {:ok, secret} = Bree.InstanceSecrets.reveal("git.github.github.com.webhook_secret")
    sig = "sha256=" <> (:crypto.mac(:hmac, :sha256, secret, body) |> Base.encode16(case: :lower))

    Req.post!(url <> "/webhooks/github",
      body: body,
      headers: [
        {"content-type", "application/json"},
        {"x-github-event", event},
        {"x-github-delivery", UUIDv7.generate()},
        {"x-hub-signature-256", sig}
      ],
      retry: false
    ).status
  end

  defp repository(path),
    do: %{
      "id" => @repos[path],
      "full_name" => path,
      "name" => path |> String.split("/") |> List.last(),
      "owner" => %{"login" => "acme"}
    }

  defp repository_of(pull), do: repository(pull["base"]["repo"]["full_name"] || "acme/api")

  @doc "A pull_request event payload for a pull request's current state."
  def pull_event(action, number, extra \\ %{}) do
    pull = pull(number) |> Map.drop(["files"])

    Map.merge(
      %{
        "action" => action,
        "number" => number,
        "pull_request" => pull,
        "repository" => repository_of(pull)
      },
      extra
    )
  end

  @doc "A completed check_suite payload for a pull request's head."
  def check_suite(number, conclusion) do
    pull = pull(number)

    %{
      "action" => "completed",
      "repository" => repository_of(pull),
      "check_suite" => %{
        "id" => System.unique_integer([:positive]),
        "head_sha" => pull["head"]["sha"],
        "status" => "completed",
        "conclusion" => conclusion,
        "pull_requests" => [%{"number" => number, "head" => %{"sha" => pull["head"]["sha"]}}]
      }
    }
  end

  ## The API

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    {:ok, raw, conn} = read_body(conn)
    body = if raw == "", do: nil, else: Jason.decode!(raw)
    path = conn.request_path
    Agent.update(__MODULE__, &%{&1 | calls: &1.calls ++ [{conn.method, path, body}]})
    {status, answer} = answer(conn.method, String.split(path, "/", trim: true), body, login(conn))
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(answer))
  end

  defp login(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer ghu_" <> login] -> login
      _ -> nil
    end
  end

  defp answer("POST", ["app", "installations", _, "access_tokens"], _, _),
    do:
      {201,
       %{
         token: "ghs_" <> Base.encode16(:crypto.strong_rand_bytes(6)),
         expires_at: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()
       }}

  defp answer("GET", ["repositories", id], _, login) when is_binary(login) do
    s = Agent.get(__MODULE__, & &1)
    path = Enum.find_value(@repos, fn {p, i} -> if to_string(i) == id, do: p end)

    {200,
     %{
       id: String.to_integer(id),
       full_name: path,
       permissions: %{
         pull: MapSet.member?(s.readers, login),
         push: MapSet.member?(s.writers, login)
       }
     }}
  end

  defp answer("GET", ["repositories", _id, "pulls", n], _, _), do: pull_answer(n)

  defp answer("GET", ["repositories", id, "commits", sha, "pulls"], _, _) do
    pulls = Agent.get(__MODULE__, &Map.values(&1.pulls))

    {200,
     Enum.filter(
       pulls,
       &(get_in(&1, ["head", "sha"]) == sha and
           to_string(get_in(&1, ["base", "repo", "id"])) == id)
     )}
  end

  defp answer("GET", ["repositories", _id, "commits", _sha, "branches-where-head"], _, _),
    do: {200, []}

  defp answer(method, ["repos", owner, name | rest], body, _login) do
    path = owner <> "/" <> name

    case @repos[path] do
      nil -> {404, %{message: "Not Found"}}
      id -> repo(method, path, id, rest, body)
    end
  end

  defp answer(_, _, _, _), do: {404, %{message: "Not Found"}}

  defp repo("GET", path, id, [], _), do: {200, %{id: id, full_name: path, default_branch: "main"}}

  defp repo("POST", path, id, ["pulls"], body) do
    number = Agent.get(__MODULE__, &(map_size(&1.pulls) + 100))

    pull =
      open_pull(number, %{
        "repository" => path,
        "title" => body["title"],
        "body" => body["body"],
        "head" => %{"sha" => sha(number, 1), "ref" => body["head"], "repo" => %{"id" => id}}
      })

    {201, Map.drop(pull, ["files"])}
  end

  defp repo("GET", _, _, ["pulls", n], _), do: pull_answer(n)

  defp repo("GET", _, _, ["pulls", n, "files"], _),
    do: {200, (pull(String.to_integer(n)) || %{})["files"] || []}

  defp repo("GET", _, _, ["pulls", n, "reviews"], _), do: {200, reviews(String.to_integer(n))}

  defp repo("POST", _, _, ["pulls", n, "reviews"], body) do
    n = String.to_integer(n)

    review = %{
      "id" => next_id(),
      "body" => body["body"],
      "event" => body["event"],
      "comments" => body["comments"] || [],
      "state" => review_state(body["event"])
    }

    Agent.update(__MODULE__, fn s ->
      %{s | reviews: Map.update(s.reviews, n, [review], &(&1 ++ [review]))}
    end)

    {200, review}
  end

  defp repo("POST", _, _, ["pulls", _n, "comments"], body),
    do: {201, %{"id" => next_id(), "body" => body["body"]}}

  defp repo("POST", _, _, ["pulls", n, "requested_reviewers"], body),
    do:
      {201,
       %{
         "number" => String.to_integer(n),
         "requested_reviewers" => Enum.map(body["reviewers"] || [], &%{"login" => &1})
       }}

  defp repo("PUT", _, _, ["pulls", n, "merge"], _) do
    n = String.to_integer(n)

    case pull(n) do
      %{"merged" => false} ->
        update_pull(n, &Map.merge(&1, %{"merged" => true, "state" => "closed"}))
        {200, %{merged: true, sha: sha(n, 99)}}

      _ ->
        {405, %{message: "Pull Request is not mergeable"}}
    end
  end

  defp repo("POST", _, _, ["issues", _n, "comments"], body),
    do: {201, %{"id" => next_id(), "body" => body["body"]}}

  defp repo("POST", _, _, ["issues", _n, "labels"], _), do: {200, []}
  defp repo("GET", _, _, ["commits", _ | _], _), do: {200, %{check_suites: [], total_count: 0}}
  defp repo(_, _, _, _, _), do: {404, %{message: "Not Found"}}

  defp pull_answer(n) do
    case pull(String.to_integer(n)) do
      nil -> {404, %{message: "Not Found"}}
      pull -> {200, Map.drop(pull, ["files"])}
    end
  end

  defp review_state("APPROVE"), do: "APPROVED"
  defp review_state("REQUEST_CHANGES"), do: "CHANGES_REQUESTED"
  defp review_state(_), do: "COMMENTED"

  defp next_id,
    do: Agent.get_and_update(__MODULE__, &{&1.next_id, %{&1 | next_id: &1.next_id + 1}})
end
