defmodule Bree.Golden.IncidentTest do
  @moduledoc "Golden workflow 3: incident response from PagerDuty, with the incident reference extension; a click acts for the person who clicked, once."
  use Bree.GoldenCase

  @entry "reference/incident/dist/src/index.js"

  defp sign(body),
    do:
      "v1=" <>
        (:crypto.mac(:hmac, :sha256, "whsec-pd-golden", body) |> Base.encode16(case: :lower))

  defp event(type, id \\ "evt-1"),
    do:
      Jason.encode!(%{
        "event" => %{
          "id" => id,
          "event_type" => type,
          "data" => %{
            "id" => "INC1",
            "title" => "API error rate above 5%",
            "service" => %{"id" => "PSVC", "summary" => "api"},
            "urgency" => "high"
          }
        }
      })

  defp run_agent(name) do
    Repo.one(
      from r in "extension_agent_runs",
        where: r.name == ^name,
        order_by: [desc: r.inserted_at],
        limit: 1,
        select: type(r.agent_id, :binary_id)
    )
    |> then(&(&1 && Repo.get(Bree.Agents.Agent, &1)))
  end

  setup ctx do
    {:ok, _} = Bree.Secrets.put(ctx.scope, "pagerduty-webhook", "secret", "whsec-pd-golden")

    {:ok, _} =
      Bree.Secrets.set(
        ctx.scope,
        "deploy-api",
        "deploy-token-golden",
        %{
          "egress" => %{
            "hosts" => ["deploy.acme.test"],
            "header" => "Authorization",
            "prefix" => "Bearer ",
            "for" => ["extensions"]
          }
        },
        grant: true
      )

    FakeAPI.answer(:golden_deploy, fn _ -> {202, %{"rolled_back" => true}} end)
    Bree.FakeRunner.hold_all()
    install(ctx, @entry)
    body = event("incident.triggered")

    assert 202 =
             connector(
               ctx,
               "incident",
               "pagerduty",
               [{"x-pagerduty-signature", sign(body)}],
               body
             )

    # Bree posts what it knows, and an investigator answers.
    investigator = eventually(fn -> run_agent("investigate") end)
    eventually(fn -> prompts(ctx, investigator) != [] end)

    {:ok, _} =
      as_agent(ctx, investigator, "respond", %{
        "answer" => %{"cause" => "the 14:02 deploy of api", "rollback" => true}
      })

    {_text, buttons} =
      eventually(fn ->
        Enum.find(slack_buttons("C0INCIDENT"), fn {_t, b} -> length(b) == 2 end)
      end)

    %{buttons: buttons}
  end

  test "a click on Roll back rolls back as the person who clicked, once", ctx do
    assert Enum.any?(
             slack_posts(),
             &(&1["channel"] == "C0INCIDENT" and &1["text"] =~ "API error rate")
           )

    {"Roll back", rollback, "rollback"} = Enum.find(ctx.buttons, &(elem(&1, 2) == "rollback"))

    # Someone who hasn't linked Slack is asked to, and nothing happens.
    200 = click(ctx, "UNOBODY", rollback, "rollback", channel: "C0INCIDENT")
    eventually(fn -> Enum.any?(slack_posts(), &(&1["text"] =~ "link your Slack account")) end)
    assert FakeAPI.calls(:golden_deploy) == []

    # Ada clicks: the deploy service is called with the organization's secret, attributed to her.
    200 = click(ctx, "UADA", rollback, "rollback", channel: "C0INCIDENT")
    [call] = eventually(fn -> FakeAPI.calls(:golden_deploy) |> then(&(&1 != [] && &1)) end)
    assert call.method == "POST" and call.path == "/rollback"
    assert call.headers["authorization"] == "Bearer deploy-token-golden"
    assert call.body == %{"service" => "api", "reason" => "the 14:02 deploy of api"}
    eventually(fn -> Enum.any?(slack_posts(), &(&1["text"] =~ "Ada rolled back api")) end)

    used = Repo.one(from e in Bree.Audit.Event, where: e.action == "extension.intent_used")
    assert used.principal_id == ctx.ada.id

    # The intent was used once; a second click acts on nothing.
    200 = click(ctx, "UADA", rollback, "rollback", channel: "C0INCIDENT")
    Process.sleep(1500)
    assert length(FakeAPI.calls(:golden_deploy)) == 1
  end

  test "Ignore acknowledges and ends; the resolved incident's later events reach nobody", ctx do
    {"Ignore", ignore, "ignore"} = Enum.find(ctx.buttons, &(elem(&1, 2) == "ignore"))
    200 = click(ctx, "UGRACE", ignore, "ignore", channel: "C0INCIDENT")
    eventually(fn -> Enum.any?(slack_posts(), &(&1["text"] =~ "chose not to roll back")) end)
    eventually(fn -> instance("incident:INC1") == nil end)
    assert FakeAPI.calls(:golden_deploy) == []
  end
end
