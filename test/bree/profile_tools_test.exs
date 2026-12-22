defmodule Bree.ProfileToolsTest do
  use Bree.DataCase, async: false

  @moduletag :capture_log

  import Ecto.Query
  alias Bree.{Network, Profiles, Repo, TestApp, TestMCPServer, Tools}
  alias Bree.Tools.Context

  @tools Config.Reader.read!("config/config.exs", env: :prod)[:bree][Bree.Tools][:tools]
  @delegation ~w(list_repositories list_tasks start_task message_task task_status task_events
                 stop_task cancel_task)
  @unwanted ~r/[Rr]epositor|\b[Tt]asks?\b|[Pp]ull.[Rr]equest|\bbree [a-z]/

  setup do
    previous = Application.get_env(:bree, Bree.Tools)
    Application.put_env(:bree, Bree.Tools, tools: @tools)
    on_exit(fn -> Application.put_env(:bree, Bree.Tools, previous) end)

    org = TestApp.org!()
    Bree.Fixtures.github!(org.org, org.owner.principal)
    Repo.put_org(org.org.id)

    {:ok, _} =
      Network.put_settings(org.owner, %{
        "requests" => %{"enabled" => true, "kinds" => ["front"]}
      })

    url = TestMCPServer.mcp_url(start_supervised!({TestMCPServer, []}))

    for {name, auth} <- [{"crm", "none"}, {"desk", "person"}] do
      {:ok, _} =
        Bree.MCP.Servers.register(
          org.owner,
          %{"name" => name, "url" => url, "kinds" => ["front"], "auth" => auth},
          "http://bree.test/cb"
        )
    end

    org
  end

  defp ctx(c, version) do
    agent =
      c.org
      |> Bree.Agents.create_agent!(nil, "front")
      |> Bree.Agents.update_agent!(profile_version_id: version && version.id)

    %Context{agent: agent, org: c.org, principal: c.owner.principal}
  end

  defp version!(c, overrides \\ %{}) do
    attrs =
      Map.merge(
        %{
          "display_name" => "Sam",
          "instructions" => "Help the support team.",
          "procedures" => [
            %{"name" => "refunds", "when" => "A refund is asked.", "body" => "Check the order."}
          ]
        },
        overrides
      )

    {:ok, version} = Profiles.publish(c.owner, "support", nil, attrs)
    version
  end

  defp names(ctx), do: MapSet.new(Tools.offered(ctx), &Tools.spec(&1).name)

  test "a profile never adds a tool, whatever it names", c do
    without = names(ctx(c, nil))
    assert "start_task" in without
    pool = Enum.to_list(without) ++ ~w(* crm__* nope__* nope request_environment respond)
    :rand.seed(:exsss, {1, 2, 3})

    for _ <- 1..40 do
      tools = Enum.random([nil, [], Enum.take_random(pool, Enum.random(1..8))])
      version = version!(c, %{"tools" => tools, "delegates" => Enum.random([true, false])})
      with_it = names(ctx(c, version))

      assert MapSet.subset?(with_it, without),
             inspect({tools, MapSet.difference(with_it, without)})

      assert "bree_help" in with_it
    end
  end

  test "patterns narrow the tools", c do
    offered = names(ctx(c, version!(c, %{"tools" => ["whoami", "crm__*"]})))
    assert "crm__echo" in offered
    refute "desk__echo" in offered
    assert Enum.sort(Enum.reject(offered, &(&1 =~ "__"))) == ["bree_help", "whoami"]
  end

  test "without delegating there are no repository or task tools, even named", c do
    version = version!(c, %{"tools" => @delegation ++ ["*"]})
    ctx = ctx(c, version)
    offered = names(ctx)
    for name <- @delegation, do: refute(name in offered)
    assert "start_task" in names(ctx(c, version!(c, %{"delegates" => true})))

    for name <- @delegation do
      assert {:error, message} = Tools.call(ctx, name, %{})
      assert message == "your profile doesn't offer #{name}"
    end

    assert {:error, :unknown_tool} = Tools.call(ctx, "no_such_tool", %{})

    outcomes =
      Repo.all(
        from e in Bree.Audit.Event,
          where: e.action == "tool.call",
          select: {fragment("?->>'tool'", e.data), e.outcome}
      )

    assert {"start_task", "denied"} in outcomes
  end

  defp read(ctx) do
    listed =
      BreeWeb.MCP.handle(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"}, ctx)

    {:reply, %{result: %{tools: tools}}} = listed

    helped =
      for question <- [
            "can I open a pull request?",
            "how do I watch a task?",
            "repositories",
            "tasks",
            "people",
            "tools",
            "procedures",
            "help",
            "network",
            "desk",
            "crm",
            "who am i",
            "invite a teammate",
            "nothing matches this zzz"
          ] do
        {:ok, answer} = Tools.call(ctx, "bree_help", %{"question" => question})
        Jason.encode!(answer)
      end

    own = Enum.reject(tools, &(&1.name =~ "__"))

    Enum.join(
      [BreeWeb.MCP.instructions(ctx), Enum.map_join(own, & &1.description) | helped],
      "\n"
    )
  end

  test "an agent that doesn't delegate reads of no repositories, tasks or bree commands", c do
    plain = read(ctx(c, version!(c)))
    assert Regex.run(@unwanted, plain) == nil
    assert plain =~ "ask an owner"
    assert read(ctx(c, nil)) =~ @unwanted
    assert read(ctx(c, version!(c, %{"delegates" => true}))) =~ "start_task"
  end

  test "procedures are read through bree_help", c do
    for delegates <- [true, false] do
      ctx = ctx(c, version!(c, %{"delegates" => delegates}))

      assert {:ok, %{"entries" => [%{"id" => "refunds", "steps" => "Check the order."} | _]}} =
               Tools.call(ctx, "bree_help", %{"question" => "refunds"})
    end
  end
end
