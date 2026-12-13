defmodule Bree.Golden.SupportTest do
  @moduledoc """
  Golden workflow 5: a support channel answered by an extension, with the
  support reference extension. The channel is routed to it, so Bree's own
  front agent stays out; its agent has other instructions, a cheaper model,
  no code tasks, and a tool that calls the company's admin API with a
  secret. A bug becomes a task; "talk to Bree" hands the thread back.
  """
  use Bree.GoldenCase

  alias Bree.Agents.Agent
  alias Bree.Tasks.Task

  @entry "reference/support/dist/src/index.js"

  defp support_runs do
    Repo.all(
      from r in "extension_agent_runs",
        where: r.name == "support",
        order_by: r.inserted_at,
        select: type(r.agent_id, :binary_id)
    )
    |> Enum.map(&Repo.get!(Agent, &1))
  end

  defp nth_run(ctx, n) do
    agent = eventually(fn -> Enum.at(support_runs(), n - 1) end)
    eventually(fn -> prompts(ctx, agent) != [] end)
    agent
  end

  test "a customer's thread is answered by the extension's agent, which looks them up, reports a bug, and hands off on request",
       ctx do
    {:ok, _} =
      Bree.Secrets.set(
        ctx.scope,
        "admin-api",
        "admin-token-golden",
        %{
          "egress" => %{
            "hosts" => ["admin.acme.test"],
            "header" => "Authorization",
            "prefix" => "Bearer ",
            "for" => ["extensions"]
          }
        },
        grant: true
      )

    FakeAPI.answer(:golden_admin, fn
      %{path: "/customers"} = r ->
        if String.contains?(r.headers["authorization"] || "", "admin-token-golden"),
          do: {200, %{"plan" => "pro", "status" => "inactive", "since" => "2025-03-01"}},
          else: {401, %{}}
    end)

    Bree.FakeRunner.hold_all()
    install(ctx, @entry)

    # A customer, who isn't a Bree member, asks in the routed channel.
    ts =
      slack_message(
        ctx,
        "UCUSTOMER",
        "C0SUPPORT1",
        "Hi, my account at cust@example.com says inactive?"
      )

    agent = nth_run(ctx, 1)
    assert agent.model == "claude-haiku-4-5"
    [prompt] = prompts(ctx, agent)
    assert prompt =~ "cust@example.com"

    # Its agent has the extension's tools and no code tasks.
    offered = tools(ctx, agent)
    assert "support__lookup_customer" in offered and "support__report_bug" in offered
    refute "start_task" in offered

    {:ok, found} =
      as_agent(ctx, agent, "support__lookup_customer", %{"email" => "cust@example.com"})

    assert Jason.decode!(found) == %{
             "plan" => "pro",
             "status" => "inactive",
             "since" => "2025-03-01"
           }

    [call] = FakeAPI.calls(:golden_admin)
    assert call.headers["authorization"] == "Bearer admin-token-golden"

    {:ok, _} =
      as_agent(ctx, agent, "respond", %{
        "answer" => %{"reply" => "Your pro plan is inactive; I can help reactivate it."}
      })

    reply =
      eventually(fn ->
        Enum.find(slack_posts(), &(&1["channel"] == "C0SUPPORT1" and &1["thread_ts"] == ts))
      end)

    assert reply["text"] =~ "reactivate"

    # Bree's own front agent never saw the channel.
    assert Repo.all(Bree.Slack.Message) == []

    # The customer replies in the thread: it's the same conversation, and a bug becomes a task.
    slack_message(ctx, "UCUSTOMER", "C0SUPPORT1", "Also, login shows a 500 error.", thread_ts: ts)
    second = nth_run(ctx, 2)
    assert hd(prompts(ctx, second)) =~ "inactive"

    {:ok, reported} =
      as_agent(ctx, second, "support__report_bug", %{
        "summary" => "Login 500",
        "details" => "A customer gets a 500 on login."
      })

    assert reported =~ "Reported"
    task = eventually(fn -> Repo.one(Task) end)
    assert task.title == "Support: Login 500"
    assert Repo.get!(Bree.Accounts.Principal, task.requested_by_id).kind == "extension"

    {:ok, _} =
      as_agent(ctx, second, "respond", %{
        "answer" => %{"reply" => "Thanks, we're looking into it."}
      })

    eventually(fn -> Enum.count(slack_posts(), &(&1["thread_ts"] == ts)) == 2 end)

    # Asking for Bree hands the thread to Bree's front agent.
    handoff_ts =
      slack_message(ctx, "UCUSTOMER", "C0SUPPORT1", "Can I talk to Bree directly?", thread_ts: ts)

    row = eventually(fn -> Repo.one(from m in Bree.Slack.Message, where: m.ts == ^handoff_ts) end)
    assert row.thread_ts == ts

    assert Repo.one(
             from o in "extension_origins", where: o.kind == "slack_thread", select: count()
           ) == 0
  end
end
