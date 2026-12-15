defmodule Bree.TestGitHub do
  @moduledoc """
  GitHub's REST API for conversations on GitHub (ADR 0036), as
  `Bree.Fixtures.github!/2`'s repository (`acme/api`, id 555, installation 7)
  has it: its issues and pull requests, their comments, reviews and review
  comments, and who may write to it. Every call is sent to the test as
  `{:github, method, path, body}`; Bree's own comments are kept as its app's.
  """
  use Agent

  @repo "/repositories/555"

  def start_link(test) do
    Agent.start_link(
      fn ->
        %{
          test: test,
          writers: MapSet.new(),
          readers: MapSet.new(),
          issues: %{},
          pulls: %{},
          comments: %{},
          reviews: %{},
          review_comments: %{},
          fail: [],
          next: 9_000
        }
      end,
      name: __MODULE__
    )
  end

  def child_spec(test), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [test]}}

  @doc "Answers the app's calls with the fake."
  def stub do
    Req.Test.stub(Bree.GitProviders.GitHub.App, &__MODULE__.call/1)
  end

  @doc "Serves the fake over HTTP, for tests with more than one node; returns its URL."
  def serve do
    {:ok, server} =
      Bandit.start_link(plug: __MODULE__, port: 0, ip: {127, 0, 0, 1}, startup_log: false)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end

  @behaviour Plug
  @impl Plug
  def init(opts), do: opts
  @impl Plug
  def call(conn, _opts), do: call(conn)

  @doc """
  Holds a thread from a process of its own, as a job on this node would:
  `{:ok, pid}` once it does; it lets go when sent `:release`.
  """
  def hold(org_id, repository_id, number) do
    parent = self()

    pid =
      spawn(fn ->
        try do
          hold_loop(parent, org_id, repository_id, number, 250)
        catch
          kind, reason -> send(parent, {:not_held, {kind, reason, __STACKTRACE__}})
        end
      end)

    receive do
      :held -> {:ok, pid}
      {:not_held, result} -> {:error, result}
    after
      40_000 -> {:error, :timeout}
    end
  end

  # A node that has just started may not be live long enough to claim yet.
  defp hold_loop(parent, org_id, repository_id, number, tries) do
    result =
      Bree.Repo.with_org(org_id, fn ->
        Bree.GitHub.Lock.with_thread(org_id, repository_id, number, fn ->
          send(parent, :held)

          receive do
            :release -> :held
          end
        end)
      end)

    cond do
      result == :held -> :ok
      tries == 0 -> send(parent, {:not_held, result})
      true -> Process.sleep(100) && hold_loop(parent, org_id, repository_id, number, tries - 1)
    end
  end

  def writers(logins), do: Agent.update(__MODULE__, &%{&1 | writers: MapSet.new(logins)})
  def readers(logins), do: Agent.update(__MODULE__, &%{&1 | readers: MapSet.new(logins)})

  def issue(number, attrs),
    do: Agent.update(__MODULE__, &put_in(&1, [:issues, number], issue_json(number, attrs)))

  def pull(number, attrs),
    do: Agent.update(__MODULE__, &put_in(&1, [:pulls, number], pull_json(number, attrs)))

  def comment(number, attrs), do: add(:comments, number, attrs)
  def review(number, attrs), do: add(:reviews, number, attrs)
  def review_comment(number, attrs), do: add(:review_comments, number, attrs)

  @doc "Calls whose `METHOD path` starts with `prefix` are answered with `status`."
  def fail(prefix, status),
    do: Agent.update(__MODULE__, &%{&1 | fail: [{prefix, status} | &1.fail]})

  def heal, do: Agent.update(__MODULE__, &%{&1 | fail: []})

  def user(login, id, type \\ "User"), do: %{"login" => login, "id" => id, "type" => type}

  defp add(kind, number, attrs) do
    Agent.get_and_update(__MODULE__, fn s ->
      id = s.next
      item = Map.merge(%{"id" => id}, stringify(attrs))
      {id, %{s | next: id + 1} |> update_in([kind, Access.key(number, [])], &(&1 ++ [item]))}
    end)
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp issue_json(number, attrs) do
    Map.merge(
      %{
        "id" => 100_000 + number,
        "number" => number,
        "title" => "Issue #{number}",
        "state" => "open",
        "body" => "",
        "user" => user("ada", 1001),
        "created_at" => "2026-12-01T10:00:00Z",
        "html_url" => "https://github.com/acme/api/issues/#{number}"
      },
      stringify(attrs)
    )
  end

  defp pull_json(number, attrs) do
    Map.merge(
      %{
        "id" => 200_000 + number,
        "number" => number,
        "title" => "Pull request #{number}",
        "state" => "open",
        "merged" => false,
        "body" => "",
        "user" => user("ada", 1001),
        "created_at" => "2026-12-01T10:00:00Z",
        "html_url" => "https://github.com/acme/api/pull/#{number}",
        "head" => %{"ref" => "feature", "label" => "acme:feature", "repo" => %{"id" => 555}},
        "base" => %{"ref" => "main"}
      },
      stringify(attrs)
    )
  end

  @doc false
  def call(conn) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    body = if raw == "", do: nil, else: Jason.decode!(raw)
    path = conn.request_path
    query = URI.decode_query(conn.query_string)
    method = conn.method
    state = Agent.get(__MODULE__, & &1)
    send(state.test, {:github, method, path, body})

    login =
      case Plug.Conn.get_req_header(conn, "authorization") do
        ["Bearer ghu_" <> login] -> login
        _ -> nil
      end

    case Enum.find(state.fail, fn {prefix, _} ->
           String.starts_with?(method <> " " <> path, prefix)
         end) do
      {_, status} ->
        json(conn, status, %{message: "failed on purpose"})

      nil ->
        answer(
          conn,
          method,
          String.replace_prefix(path, @repo, ""),
          path,
          query,
          body,
          login,
          state
        )
    end
  end

  defp answer(conn, "POST", _, "/app/installations/" <> _, _q, _body, _login, _s),
    do: json(conn, 201, %{token: "ghs_inst", expires_at: "x"})

  defp answer(conn, "GET", "", @repo, _q, _body, login, s) when login != nil,
    do: json(conn, 200, %{id: 555, permissions: %{pull: MapSet.member?(s.readers, login)}})

  defp answer(conn, "GET", "/collaborators/" <> rest, _p, _q, _body, _login, s) do
    [login, "permission"] = String.split(rest, "/")

    if MapSet.member?(s.writers, login),
      do: json(conn, 200, %{permission: "write", role_name: "write"}),
      else: json(conn, 200, %{permission: "read", role_name: "read"})
  end

  defp answer(conn, "GET", "/issues/" <> rest, _p, q, _body, _login, s) do
    case String.split(rest, "/") do
      [n] -> found(conn, s.issues[String.to_integer(n)])
      [n, "comments"] -> page(conn, Map.get(s.comments, String.to_integer(n), []), q, :since)
    end
  end

  defp answer(conn, "GET", "/pulls/" <> rest, _p, q, _body, _login, s) do
    case String.split(rest, "/") do
      [n] ->
        found(conn, s.pulls[String.to_integer(n)])

      [n, "reviews"] ->
        page(conn, Map.get(s.reviews, String.to_integer(n), []), q, nil)

      [n, "comments"] ->
        page(conn, Map.get(s.review_comments, String.to_integer(n), []), q, :since)
    end
  end

  defp answer(conn, "POST", path, _p, _q, %{"content" => _}, _login, _s) do
    if String.ends_with?(path, "/reactions"),
      do: json(conn, 201, %{id: next()}),
      else: json(conn, 404, %{})
  end

  defp answer(conn, "DELETE", _path, _p, _q, _body, _login, _s),
    do: Plug.Conn.send_resp(conn, 204, "")

  defp answer(conn, "POST", "/issues/" <> rest, _p, _q, %{"body" => text}, _login, _s) do
    [n, "comments"] = String.split(rest, "/")
    id = own(:comments, String.to_integer(n), text)

    json(conn, 201, %{
      id: id,
      html_url: "https://github.com/acme/api/issues/#{n}#issuecomment-#{id}"
    })
  end

  defp answer(conn, "POST", "/pulls/" <> rest, _p, _q, %{"body" => text}, _login, _s) do
    [n, "comments", top, "replies"] = String.split(rest, "/")

    id =
      own(:review_comments, String.to_integer(n), text, %{
        "in_reply_to_id" => String.to_integer(top)
      })

    json(conn, 201, %{id: id, html_url: "https://github.com/acme/api/pull/#{n}#discussion_r#{id}"})
  end

  defp answer(conn, "PATCH", "/issues/comments/" <> _id, _p, _q, _body, _login, _s),
    do: json(conn, 200, %{})

  defp answer(conn, "PATCH", "/pulls/comments/" <> _id, _p, _q, _body, _login, _s),
    do: json(conn, 200, %{})

  defp answer(conn, _method, _path, _p, _q, _body, _login, _s),
    do: json(conn, 404, %{message: "Not Found"})

  defp next, do: Agent.get_and_update(__MODULE__, &{&1.next, %{&1 | next: &1.next + 1}})

  # What Bree posts is its app's, as GitHub shows it to every later reader.
  defp own(kind, number, text, extra \\ %{}) do
    add(
      kind,
      number,
      Map.merge(extra, %{
        "body" => text,
        "user" => user("bree-test[bot]", 4242, "Bot"),
        "created_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      })
    )
  end

  defp found(conn, nil), do: json(conn, 404, %{message: "Not Found"})
  defp found(conn, item), do: json(conn, 200, item)

  defp page(conn, items, q, since) do
    items =
      case {since, q["since"]} do
        {:since, at} when is_binary(at) -> Enum.filter(items, &(&1["created_at"] >= at))
        _ -> items
      end

    per = String.to_integer(q["per_page"] || "30")
    n = String.to_integer(q["page"] || "1")
    json(conn, 200, items |> Enum.drop((n - 1) * per) |> Enum.take(per))
  end

  defp json(conn, status, body), do: conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
end
