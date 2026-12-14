defmodule Bree.InstructionsBudgetTest do
  @moduledoc """
  ADR 0013's budget: the session prompt, and what a harness shows upfront
  (the MCP server's instructions and the tools marked to load upfront), stay
  small. Tokens are estimated at four bytes each.
  """
  use Bree.DataCase, async: false

  alias Bree.{Network, Repo, Scope}
  alias Bree.Agents.{Agent, Instructions}
  alias Bree.Tools.Context

  @tools Config.Reader.read!("config/config.exs", env: :prod)[:bree][Bree.Tools][:tools]

  # The largest prompt each kind of agent can get, with every optional part on.
  @prompt_budget %{"front" => 720, "task" => 720, "run" => 350}
  @upfront_budget %{"front" => 1150, "task" => 450, "run" => 420}

  setup do
    n = System.unique_integer([:positive])

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme-#{n}", atespace: "acme-#{n}"})

    {_user, owner} = Bree.Fixtures.member!(org, "ada", "owner")
    repo = Bree.Fixtures.github!(org, owner)
    Repo.put_org(org.id)

    {:ok, _} =
      Network.put_settings(Scope.new(org, owner), %{
        "requests" => %{"enabled" => true, "kinds" => ["front", "task", "run"]}
      })

    %{org: org, owner: owner, repo: %{repo | push_branches: ["bree/*"]}}
  end

  defp tokens(text), do: div(byte_size(text) + 3, 4)

  defp agent(c, kind), do: %Agent{id: Ecto.UUID.generate(), kind: kind, org_id: c.org.id}

  test "every kind of agent's session prompt is within its budget, and points to bree_help", c do
    task = %Bree.Tasks.Task{branch: "bree/x", pull_request: 7}

    for {kind, budget} <- @prompt_budget do
      prompt = Instructions.system_prompt(agent(c, kind), c.repo, task)
      assert prompt =~ "bree_help", "#{kind} prompt points to bree_help"

      assert tokens(prompt) <= budget,
             "#{kind} prompt: #{tokens(prompt)} tokens, budget #{budget}"
    end
  end

  test "what a harness loads upfront is within budget for every kind of agent", c do
    previous = Application.get_env(:bree, Bree.Tools)
    Application.put_env(:bree, Bree.Tools, tools: @tools)
    on_exit(fn -> Application.put_env(:bree, Bree.Tools, previous) end)

    for {kind, budget} <- @upfront_budget do
      ctx = %Context{agent: agent(c, kind), org: c.org, principal: c.owner, repository: c.repo}
      instructions = BreeWeb.MCP.instructions(ctx)

      upfront =
        for t <- Bree.Tools.list(ctx), is_atom(t), Map.get(t.catalog(), :always_load, false) do
          Jason.encode!(%{
            name: t.name(),
            description: t.description(),
            inputSchema: t.input_schema()
          })
        end

      assert upfront != [], "#{kind} loads something upfront"
      total = tokens(instructions <> Enum.join(upfront))
      assert total <= budget, "#{kind} upfront: #{total} tokens, budget #{budget}"
      assert String.length(instructions) < 2048
    end
  end

  test "the MCP servers listed in the instructions are bounded under Claude Code's cut", c do
    previous = Application.get_env(:bree, Bree.Tools)
    Application.put_env(:bree, Bree.Tools, tools: @tools)
    on_exit(fn -> Application.put_env(:bree, Bree.Tools, previous) end)

    url = Bree.TestMCPServer.mcp_url(start_supervised!({Bree.TestMCPServer, []}))

    for i <- 1..25 do
      name = "server-#{i}-" <> String.duplicate("x", 20)
      description = String.duplicate("A long description. ", 10)

      {:ok, _} =
        Bree.MCP.Servers.register(
          Scope.new(c.org, c.owner),
          %{
            "name" => name,
            "url" => url,
            "kinds" => ["front", "task", "run"],
            "description" => description
          },
          "http://bree.test/callback"
        )
    end

    for kind <- ["front", "task", "run"] do
      ctx = %Context{agent: agent(c, kind), org: c.org, principal: c.owner, repository: c.repo}
      instructions = BreeWeb.MCP.instructions(ctx)
      listed = length(Regex.scan(~r/^- server-/m, instructions))
      assert listed in 1..20
      assert instructions =~ "- and #{25 - listed} more; search by name"
      assert String.length(instructions) < 3500, "#{kind}: #{String.length(instructions)}"
    end
  end
end
