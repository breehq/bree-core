defmodule Bree.TestExtensions do
  @moduledoc """
  A scripted extension worker for tests, answering the core's protocol calls
  in the test's process: `describe` with a manifest, `handle` with a function
  the test gives, which may call actions as a worker would.
  """

  alias Bree.Extensions.Actions

  @doc "No backoff between attempts in tests."
  def backoff(_n), do: 0

  @doc "A manifest with defaults, merged with `overrides`."
  def manifest(overrides \\ %{}) do
    Map.merge(
      %{
        "protocol" => 2,
        "name" => "review-loop",
        "sdk" => %{"name" => "test", "version" => "0"},
        "state_version" => 1,
        "workflow_instances" => [
          %{
            "type" => "pull_request",
            "subscriptions" => [
              %{
                "id" => "opened",
                "source" => "github",
                "type" => "pull_request",
                "actions" => ["opened"],
                "key" => ~S"pr:{repository.id}#{pull_request.number}",
                "start" => true
              },
              %{
                "id" => "review",
                "source" => "github",
                "type" => "pull_request_review",
                "key" => ~S"pr:{repository.id}#{pull_request.number}"
              }
            ]
          }
        ],
        "permissions" => %{
          "repositories" => ["acme/api"],
          "github" => %{"pull_requests" => "write", "checks" => "read"}
        }
      },
      overrides
    )
  end

  @doc """
  Makes the worker answer `describe` with `manifest` and `handle` with
  `handler.(body)`, which returns the answer map or `{:status, code, text}`.
  Every handle body is sent to the test process as `{:handled, body}`.
  """
  def worker(manifest, handler) do
    test = self()
    scope = Bree.Repo.scope()

    Req.Test.stub(Bree.Extensions.Worker, fn conn ->
      # The core calls workers from a process of its own; the handler acts as the test would.
      Process.put(:bree_test_pid, test)
      with {:org, org_id} <- scope, nil <- Bree.Repo.scope(), do: Bree.Repo.put_org(org_id)

      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      case conn.request_path do
        "/describe" ->
          Req.Test.json(conn, manifest)

        "/handle" ->
          send(test, {:handled, body})

          case handler.(body) do
            {:status, code, text} -> Plug.Conn.send_resp(conn, code, text)
            answer -> Req.Test.json(conn, answer)
          end
      end
    end)
  end

  @doc "The test's process, from inside a worker handler."
  def test_pid, do: Process.get(:bree_test_pid) || self()

  @doc "Calls an action as the worker handling `body` would."
  def act(body, action, args, seq \\ nil) do
    {:ok, ctx} = Actions.authenticate(body["delivery"]["token"])
    Actions.call(ctx, action, args, seq)
  end

  @doc "A GitHub pull_request webhook payload for acme/api (repository id 555)."
  def pull_request(action, number, opts \\ []) do
    %{
      "action" => action,
      "number" => number,
      "pull_request" => %{
        "id" => 9000 + number,
        "number" => number,
        "draft" => false,
        "head" => %{"sha" => opts[:sha] || "a" |> String.duplicate(40), "ref" => "feature"},
        "labels" => Enum.map(opts[:labels] || [], &%{"name" => &1})
      },
      "repository" => %{"id" => 555, "full_name" => "acme/api"},
      "sender" => %{"login" => opts[:sender] || "ada", "type" => "User"},
      "installation" => %{"id" => 7}
    }
  end
end
