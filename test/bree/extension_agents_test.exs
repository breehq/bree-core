defmodule Bree.ExtensionAgentsTest do
  @moduledoc """
  Extensions and agents (ADR 0030): `agents.run` short-lived agents that
  answer through `respond`, tasks an extension starts, and the provenance
  tools it offers them, routed to the workflow instance that started them. Jobs run as
  in production; agents talk to the fake runner.
  """
  use Bree.DataCase, async: false

  import Mox
  import Bree.TestExtensions
  alias Bree.{Agents, Extensions, FakeRunner, Repo, Scope, Tools}
  alias Bree.Extensions.WorkflowInstance
  alias Bree.Tasks.Task
  alias Bree.Tools.Context

  setup :set_mox_global

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
    Req.Test.set_req_test_to_shared()
    start_supervised!(FakeRunner)
    previous = Application.get_env(:bree, Bree.Runner)
    Application.put_env(:bree, Bree.Runner, impl: FakeRunner)
    on_exit(fn -> Application.put_env(:bree, Bree.Runner, previous) end)

    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)
    stub(Bree.SubstrateMock, :put_egress_policy, fn _, _, _ -> {:ok, %{}} end)
    stub(Bree.SubstrateMock, :suspend_actor, fn _, _, _ -> {:ok, %{}} end)
    stub(Bree.SubstrateMock, :delete_actor, fn _, _ -> {:ok, %{}} end)

    stub(Bree.BuilderMock, :fetch_git, fn _org, _url, ref, _cred ->
      {:ok,
       %{
         tree: String.duplicate("a", 64),
         commit: String.duplicate("c", 40),
         ref: "refs/heads/" <> (ref || "main"),
         environments: [],
         digests: %{}
       }}
    end)

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {ada_user, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    Repo.put_org(org.id)
    repo = Bree.Fixtures.github!(org, ada)
    Bree.Fixtures.link_github!(ada_user, "ada")
    Bree.Fixtures.stub_github(["ada"])

    Repo.insert!(%Bree.Runtimes.Runtime{
      org_id: org.id,
      status: "ready",
      template: "sandbox-test",
      spec_digest: "test"
    })

    scope = Scope.new(org, ada)
    {:ok, _} = Bree.Secrets.put(scope, "anthropic", "anthropic_oauth_token", "sk-ant-oat-test")
    start_supervised!(Bree.TestJobs)
    %{org: org, ada: ada, repo: repo, scope: scope}
  end

  defp manifest_with_tools do
    manifest(%{
      "tools" => [
        %{
          "name" => "report_fixup",
          "description" => "Report which findings you fixed.",
          "input_schema" => %{
            "type" => "object",
            "properties" => %{"fixed" => %{"type" => "array", "items" => %{"type" => "string"}}},
            "required" => ["fixed"]
          },
          "workflow_instance_type" => "pull_request"
        }
      ],
      "permissions" => %{
        "repositories" => ["acme/api"],
        "github" => %{"pull_requests" => "write"},
        "tasks" => %{"start" => true, "max_concurrent" => 2},
        "agents" => %{"run" => true, "max_concurrent" => 2, "per_day" => 10}
      }
    })
  end

  defp install(ctx, handler, tool_handler \\ nil) do
    test = self()

    scope = Repo.scope()

    Req.Test.stub(Bree.Extensions.Worker, fn conn ->
      with {:org, org_id} <- scope, nil <- Repo.scope(), do: Repo.put_org(org_id)
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      case conn.request_path do
        "/describe" ->
          Req.Test.json(conn, manifest_with_tools())

        "/handle" ->
          send(test, {:handled, body})
          Req.Test.json(conn, handler.(body))

        "/tool" ->
          send(test, {:tool, body})
          Req.Test.json(conn, tool_handler.(body))
      end
    end)

    {:ok, v, _} =
      Extensions.register_url(ctx.scope, "http://worker.test", Extensions.new_worker_secret())

    {:ok, _} = Extensions.approve(ctx.scope, v.id)
  end

  defp open_pr(ctx, number) do
    connection = Repo.get!(Bree.Git.Repository, ctx.repo.id).connection_id

    {:ok, _} =
      Bree.Events.GitHub.record(
        connection,
        UUIDv7.generate(),
        "pull_request",
        pull_request("opened", number)
      )
  end

  defp wait_until(fun, n \\ 200) do
    cond do
      fun.() -> :ok
      n == 0 -> flunk("condition never held")
      true -> Process.sleep(25) && wait_until(fun, n - 1)
    end
  end

  defp run_agent do
    Repo.one(from a in Bree.Agents.Agent, where: a.kind == "run")
  end

  test "a short-lived agent answers through respond, and the workflow instance gets the answer",
       ctx do
    install(ctx, fn body ->
      case body["delivery"]["kind"] do
        "event" ->
          {:ok, %{"run_id" => _}} =
            act(
              body,
              "agents.run",
              %{
                "name" => "review",
                "instructions" => "Review pull request 1. hold",
                "context" => %{"diff" => "+ hello"},
                "answer_schema" => %{
                  "type" => "object",
                  "properties" => %{"verdict" => %{"enum" => ["approve", "changes"]}},
                  "required" => ["verdict"]
                }
              },
              1
            )

          %{"state" => %{"step" => "reviewing"}}

        "agent_run" ->
          %{
            "state" => %{
              "step" => "reviewed",
              "verdict" => body["event"]["payload"]["answer"]["verdict"],
              "type" => body["event"]["type"]
            }
          }
      end
    end)

    open_pr(ctx, 1)
    wait_until(fn -> run_agent() != nil end)
    agent = run_agent()
    wait_until(fn -> FakeRunner.prompts({"acme", Repo.reload(agent).sandbox_name}) != [] end)
    [prompt] = FakeRunner.prompts({"acme", Repo.reload(agent).sandbox_name})
    assert prompt =~ "Review pull request 1."
    assert prompt =~ "respond"
    assert prompt =~ "review-loop extension"

    tool_ctx = %Context{agent: Repo.reload(agent), org: ctx.org}
    assert Enum.any?(Tools.list(tool_ctx), &(Tools.spec(&1).name == "respond"))
    assert {:error, msg} = Tools.call(tool_ctx, "respond", %{"answer" => %{"verdict" => "maybe"}})
    assert msg =~ "verdict"
    assert {:ok, _} = Tools.call(tool_ctx, "respond", %{"answer" => %{"verdict" => "changes"}})
    assert {:error, _} = Tools.call(tool_ctx, "respond", %{"answer" => %{"verdict" => "approve"}})

    wait_until(fn ->
      (a = Repo.one(from a in WorkflowInstance, where: a.key == "pr:555#1")) &&
        a.state["step"] == "reviewed"
    end)

    a = Repo.one(from a in WorkflowInstance, where: a.key == "pr:555#1")

    assert a.state == %{
             "step" => "reviewed",
             "verdict" => "changes",
             "type" => "agent_run.answered"
           }
  end

  test "a short-lived agent that finishes without answering fails the run", ctx do
    install(ctx, fn body ->
      case body["delivery"]["kind"] do
        "event" ->
          {:ok, _} =
            act(
              body,
              "agents.run",
              %{
                "name" => "review",
                "instructions" => "Say hi.",
                "answer_schema" => %{"type" => "object"}
              },
              1
            )

          %{}

        "agent_run" ->
          %{
            "state" => %{
              "type" => body["event"]["type"],
              "error" => body["event"]["payload"]["error"]
            }
          }
      end
    end)

    open_pr(ctx, 1)

    wait_until(
      fn ->
        (a = Repo.one(from a in WorkflowInstance, where: a.key == "pr:555#1")) && a.state != nil
      end,
      400
    )

    a = Repo.one(from a in WorkflowInstance, where: a.key == "pr:555#1")
    assert a.state["type"] == "agent_run.failed"
    assert a.state["error"] =~ "without calling respond"
  end

  test "a task an extension starts runs as the extension and is offered its tools, which reach the workflow instance",
       ctx do
    install(
      ctx,
      fn body ->
        case body["delivery"]["kind"] do
          "event" ->
            {:ok, %{"task" => task}} =
              act(
                body,
                "tasks.start",
                %{
                  "repository" => "acme/api",
                  "title" => "Fix the findings",
                  "instructions" => "hold until told",
                  "tools" => ["report_fixup"]
                },
                1
              )

            %{"state" => %{"task" => task["id"]}}

          _ ->
            %{}
        end
      end,
      fn body ->
        %{
          "result" => "noted",
          "state" =>
            Map.put(body["workflow_instance"]["state"], "fixed", body["arguments"]["fixed"])
        }
      end
    )

    open_pr(ctx, 1)
    wait_until(fn -> Repo.one(Task) != nil end)
    task = Repo.one(Task)
    principal = Repo.get!(Bree.Accounts.Principal, task.requested_by_id)
    assert principal.kind == "extension"
    agent = Agents.Agent |> Repo.get!(task.agent_id)
    wait_until(fn -> FakeRunner.prompts({"acme", Repo.reload(agent).sandbox_name}) != [] end)

    assert hd(FakeRunner.prompts({"acme", Repo.reload(agent).sandbox_name})) =~
             "From the review-loop extension"

    tool_ctx = %Context{agent: Repo.reload(agent), org: ctx.org, principal: principal}
    names = Tools.list(tool_ctx) |> Enum.map(&Tools.spec(&1).name)
    assert "review-loop__report_fixup" in names

    assert {:error, _} =
             Tools.call(tool_ctx, "review-loop__report_fixup", %{"fixed" => "not a list"})

    assert {:ok, "noted"} =
             Tools.call(tool_ctx, "review-loop__report_fixup", %{"fixed" => ["f1"]})

    assert_received {:tool, %{"caller" => %{"kind" => "task"}, "tool" => "report_fixup"}}

    a = Repo.one(from a in WorkflowInstance, where: a.key == "pr:555#1")
    assert a.state == %{"task" => task.id, "fixed" => ["f1"]}

    # The task's events name the extension as their cause.
    ended = Repo.one(from e in Bree.Events.Event, where: e.type == "task.started")

    assert ended.causation["extension"] == "review-loop" or
             ended.causation["principal"]["kind"] == "extension"
  end

  test "the workflow instance that started a task hears it expired", ctx do
    on_exit(&Bree.Clock.reset/0)

    Repo.insert!(%Bree.Accounts.Principal{
      org_id: ctx.org.id,
      kind: "bree",
      handle: "bree",
      name: "Bree"
    })

    install(ctx, fn body ->
      state = body["workflow_instance"]["state"] || %{}

      case body["delivery"]["kind"] do
        "event" ->
          {:ok, %{"task" => task}} =
            act(
              body,
              "tasks.start",
              %{"repository" => "acme/api", "title" => "Tidy", "instructions" => "tidy up"},
              1
            )

          %{"state" => %{"task" => task["id"], "ended" => []}}

        "task" ->
          event = body["event"]

          if event["type"] == "task.ended",
            do: %{"state" => Map.update!(state, "ended", &(&1 ++ [event["payload"]]))},
            else: %{}
      end
    end)

    open_pr(ctx, 1)
    wait_until(fn -> Repo.one(Task) != nil end)
    task = Repo.one(Task)
    instance = fn -> Repo.one(from a in WorkflowInstance, where: a.key == "pr:555#1") end
    wait_until(fn -> match?([%{"status" => "idle"}], instance.().state["ended"]) end, 400)
    wait_until(fn -> Bree.Agents.Server.whereis(task.agent_id) == nil end)

    Bree.Clock.advance(15 * 24 * 3_600_000)
    :ok = Bree.Tasks.Expiry.sweep()
    assert Repo.reload(task).status == "expired"

    wait_until(fn -> length(instance.().state["ended"]) == 2 end, 400)

    assert [_, %{"id" => id, "status" => "expired", "reason" => "inactive"}] =
             instance.().state["ended"]

    assert id == task.id
    wait_until(fn -> Repo.get!(Agents.Agent, task.agent_id).status == "deleted" end)
  end
end
