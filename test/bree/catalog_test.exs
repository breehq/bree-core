defmodule Bree.CatalogTest do
  use Bree.DataCase, async: true

  alias Bree.{Catalog, Network, Repo, Scope}
  alias Bree.Agents.Agent
  alias Bree.Catalog.{Procedures, Requirement}
  alias Bree.Tools.{Context, Tool}

  @tools Config.Reader.read!("config/config.exs", env: :prod)[:bree][Bree.Tools][:tools]

  setup do
    n = System.unique_integer([:positive])

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme-#{n}", atespace: "acme-#{n}"})

    {_user, owner} = Bree.Fixtures.member!(org, "ada", "owner")
    repo = Bree.Fixtures.github!(org, owner)
    Repo.put_org(org.id)
    %{org: org, owner: owner, repo: repo, entries: Catalog.entries(@tools)}
  end

  defp ctx(c, kind, repo),
    do: %Context{
      agent: %Agent{id: Ecto.UUID.generate(), kind: kind, org_id: c.org.id},
      org: c.org,
      principal: c.owner,
      repository: repo
    }

  defp ask(c, kind, question, repo \\ nil) do
    Enum.map(Catalog.search(question, c.entries), &Catalog.for_agent(&1, ctx(c, kind, repo)))
  end

  defp ids(question, c), do: Enum.map(Catalog.search(question, c.entries), & &1.id)

  describe "completeness" do
    test "every tool module is registered, and every registered tool has a full entry", c do
      {:ok, modules} = :application.get_key(:bree, :modules)

      tool_modules =
        for m <- modules,
            not String.starts_with?(inspect(m), "Bree.TestTools."),
            Code.ensure_loaded?(m),
            Bree.Tools.Tool in List.flatten(
              Keyword.get_values(m.module_info(:attributes), :behaviour)
            ),
            do: m

      assert Enum.sort(tool_modules) == Enum.sort(@tools),
             "every tool module must be in config/config.exs's tool list"

      sections = Keyword.keys(Catalog.sections())

      for tool <- @tools do
        entry = Catalog.tool_entry(tool)
        assert entry.section in sections, "#{entry.id}: unknown section #{entry.section}"
        assert is_binary(entry.when) and entry.when != "", "#{entry.id} says when to use it"
        assert entry.what == tool.description()
        assert entry.needs -- Requirement.all() == [], "#{entry.id}: unknown requirement"

        assert entry.what =~ ~r/^[A-Z][a-z]+( [a-z]+)*( [A-Z]+)?:/,
               "#{entry.id} starts with its topic"
      end

      ids = Enum.map(c.entries, & &1.id)
      assert ids == Enum.uniq(ids)
      assert "bree_help" in ids
    end

    test "every API route is in the catalog, and every route the catalog names exists", c do
      routes =
        for r <- Phoenix.Router.routes(BreeWeb.Router),
            String.starts_with?(r.path, "/api/v0/"),
            do: "#{r.verb |> Atom.to_string() |> String.upcase()} #{r.path}"

      named = c.entries |> Enum.flat_map(& &1.api) |> Enum.uniq()
      assert routes -- named == [], "API routes without a catalog entry"
      assert named -- routes == [], "catalog entries naming routes that don't exist"
    end

    test "procedures are skills with a name matching their directory and a description" do
      assert ["change-environment", "request-network-access", "write-an-extension"] --
               Procedures.names() == []

      for name <- Procedures.names() do
        meta = Procedures.frontmatter(name)
        assert meta["name"] == name
        assert byte_size(meta["description"] || "") > 40

        for {k, v} <- meta,
            do:
              refute(
                v =~ ~r/: | #|^["'\[{>|&*!%@`]/,
                "#{name}: #{k} must read the same as a plain YAML scalar"
              )
      end

      assert Procedures.file("write-an-extension", "references/guide.md") ==
               Bree.Tools.Extensions.Guide.call(nil, %{}) |> elem(1)
    end
  end

  describe "search" do
    test "finds what people ask for in their own words", c do
      assert hd(ids("can I open a pull request?", c)) == "open_pull_request"
      assert "task_events" in Enum.take(ids("how do I watch a task?", c), 2)
      assert hd(ids("curl says could not resolve host", c)) == "network_policy"
      assert "slack" in ids("connect slack", c)
      assert "write-an-extension" in Enum.take(ids("write an extension", c), 2)

      assert "change-environment" in ids(
               "the sandbox is missing a package, change the environment",
               c
             )

      assert "secrets" in ids("I need an API key for Linear", c)
      assert ids("xyzzy plugh", c) == []
    end

    test "an exact name comes first, and a section's name gets the section", c do
      assert hd(ids("start_task", c)) == "start_task"
      assert hd(ids("request-network-access", c)) == "request-network-access"

      network = ids("network", c)
      assert "network_policy" in network and "network-rules" in network
      assert Enum.all?(Catalog.search("network", c.entries), &(&1.section == :network))
    end
  end

  describe "availability" do
    test "a tool is available to its kind of agent, and for others says who can", c do
      assert [
               %{
                 "id" => "open_pull_request",
                 "status" => "available",
                 "use" => "call open_pull_request"
               }
               | _
             ] =
               ask(c, "task", "open a pull request", c.repo)

      assert [%{"status" => "other_agent", "agents" => ["task"], "how" => how} | _] =
               ask(c, "front", "open a pull request")

      assert how =~ "start_task"

      assert [%{"id" => "list_repositories", "status" => "other_agent", "how" => how} | _] =
               ask(c, "task", "list_repositories")

      assert how =~ "front agent"

      assert [
               %{
                 "id" => "start_task",
                 "status" => "other_agent",
                 "how" => "Not available to you." <> _
               }
               | _
             ] =
               ask(c, "run", "start_task")
    end

    test "a tool missing a setting says what's missing and the owner's command", c do
      assert [%{"status" => "needs_setup", "missing" => [missing]} | _] =
               ask(c, "task", "request_network_access", c.repo)

      assert missing["setup"] == "an owner runs: bree network requests enable --kind task"
      refute Tool.offered?(Bree.Tools.Network.RequestNetworkAccess, ctx(c, "task", c.repo))

      {:ok, _} =
        Network.put_settings(Scope.new(c.org, c.owner), %{
          "requests" => %{"enabled" => true, "repositories" => ["acme/api"]}
        })

      assert [%{"status" => "available"} | _] = ask(c, "task", "request_network_access", c.repo)
      assert Tool.offered?(Bree.Tools.Network.RequestNetworkAccess, ctx(c, "task", c.repo))

      assert [%{"status" => "needs_setup", "missing" => [%{"setup" => setup}]} | _] =
               ask(c, "front", "request_network_access")

      assert setup == "an owner runs: bree network requests enable --kind front"
    end

    test "a tool that needs a connection is offered once it's connected", c do
      assert [%{"id" => "slack_channels", "status" => "needs_setup", "missing" => [m]} | _] =
               ask(c, "front", "slack_channels")

      assert m["setup"] == "an owner runs: bree slack connect"

      Repo.insert!(%Bree.Slack.Connection{
        org_id: c.org.id,
        team_id: "T1",
        team_name: "Acme",
        app_id: "A1",
        bot_user_id: "UBOT",
        status: "active",
        keyring: "local",
        bot_token: "sealed",
        installed_by_id: c.owner.id
      })

      assert [%{"id" => "slack_channels", "status" => "available"} | _] =
               ask(c, "front", "slack_channels")
    end

    test "what people do comes with the commands", c do
      assert [%{"id" => "slack", "status" => "people", "how" => how} | _] =
               ask(c, "front", "connect slack")

      assert how =~ "bree slack connect"
    end

    test "a procedure comes with its steps", c do
      assert [%{"status" => "available", "steps" => steps, "files" => files} | _] =
               ask(c, "task", "request-network-access")

      assert steps =~ "network_policy"
      assert files == []

      assert [%{"files" => ["references/guide.md"]} | _] = ask(c, "front", "write-an-extension")
    end

    test "a tool's status agrees with whether it's offered, for every kind", c do
      for kind <- ["front", "task", "run"], repo <- [nil, c.repo], tool <- @tools do
        ctx = ctx(c, kind, repo)

        assert Catalog.status(Catalog.tool_entry(tool), ctx) == :available ==
                 Tool.offered?(tool, ctx),
               "#{tool.name()} for #{kind}"
      end
    end

    test "for people, every kind of agent's status in the organization", c do
      [entry] = Enum.filter(c.entries, &(&1.id == "request_network_access"))
      view = Catalog.for_people(entry, c.org)

      assert %{"front" => %{"status" => "needs_setup"}, "task" => %{"status" => "needs_setup"}} =
               view["agents"]

      assert view["cli"] != [] and view["api"] != []
    end
  end
end
