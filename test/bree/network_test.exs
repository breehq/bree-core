defmodule Bree.NetworkTest do
  use Bree.DataCase, async: false

  import Mox
  alias Bree.{Fixtures, Network, Repo, Scope, Secrets}
  alias Bree.Agents.{Agent, Provisioner}
  alias Bree.Builds.Build
  alias Bree.Network.{Host, Policy, Request, Rule}

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    {:ok, org} =
      Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "bree-acme"})

    {_, owner} = Fixtures.member!(org, "ada", "owner")
    {_, member} = Fixtures.member!(org, "bob", "member")
    repo = Fixtures.github!(org, owner)
    scope = Scope.new(org, owner)
    stub(Bree.SubstrateMock, :put_egress_policy, fn _, _, _ -> {:ok, %{}} end)

    Repo.with_org(org.id, fn ->
      {:ok, _} = Secrets.set(scope, "anthropic", "sk-ant-api03-live", nil)
      Network.put_defaults(org.id)
      {:ok, _} = Network.put_settings(scope, %{"ceiling" => ["api.stripe.com"]})

      conv =
        Repo.insert!(%Bree.Conversations.Conversation{org_id: org.id, created_by_id: owner.id})

      agent = fn kind, sandbox ->
        Repo.insert!(%Agent{
          org_id: org.id,
          conversation_id: conv.id,
          kind: kind,
          harness: "claude-code",
          sandbox_name: sandbox,
          status: "ready"
        })
      end

      task_agent = agent.("task", "task-1")
      front = agent.("front", "front-1")
      run = agent.("run", "run-1")

      build =
        Repo.insert!(%Build{
          org_id: org.id,
          repository_id: repo.id,
          environment: "web",
          principal_id: owner.id,
          tree: String.duplicate("b", 64),
          ref: "refs/heads/main",
          commit: String.duplicate("c", 40),
          digest: "d-web",
          status: "ready",
          network: %{
            "allow" => [%{"hosts" => ["api.stripe.com"], "ports" => [443], "mode" => "inspect"}]
          }
        })

      task =
        Repo.insert!(%Bree.Tasks.Task{
          org_id: org.id,
          conversation_id: conv.id,
          agent_id: task_agent.id,
          requested_by_id: owner.id,
          repository_id: repo.id,
          build_id: build.id,
          environment: "web",
          ref: "refs/heads/main",
          commit: String.duplicate("c", 40),
          title: "t",
          intent: "i",
          status: "working"
        })

      %{
        org: org,
        scope: scope,
        member: Scope.new(org, member),
        repo: repo,
        task_agent: task_agent,
        front: front,
        run: run,
        task: task,
        build: build
      }
    end)
  end

  defp rules(ctx, agent, opts \\ []) do
    Repo.with_org(ctx.org.id, fn ->
      Provisioner.rules(agent, Provisioner.repository(agent), opts)
    end)
  end

  defp hostnames(rules), do: for(r <- rules, {_, %{hostnames: hs}} <- r, h <- hs, do: h)

  defp kind_of(rules, host) do
    Enum.find_value(rules, fn r ->
      [{kind, %{hostnames: hs} = rule}] = Map.to_list(r)
      if host in hs, do: {kind, rule[:ports]}
    end)
  end

  defp ceiling(ctx, hosts, extra \\ %{}) do
    Repo.with_org(ctx.org.id, fn ->
      Network.put_settings(ctx.scope, Map.merge(%{"ceiling" => hosts}, extra))
    end)
  end

  describe "host patterns" do
    test "names, one-label wildcards and * are patterns; private suffixes and IPs aren't" do
      assert {:ok, "api.example.com"} = Host.normalize("API.example.com")
      assert {:ok, "*.example.com"} = Host.normalize("*.example.com")
      assert {:ok, "*"} = Host.normalize("*")

      for bad <-
            ~w(localhost example 10.0.0.1 *.*.example.com a.*.example.com core.bree.svc db.local x.cluster.local metadata.google.internal example.com.) do
        assert {:error, _} = Host.normalize(bad), bad
      end
    end

    test "coverage follows the gateway: a wildcard covers one label deeper, never its base or two deeper" do
      assert Host.covers?("*", "anything.example.com")
      assert Host.covers?("*.example.com", "api.example.com")
      assert Host.covers?("*.example.com", "*.example.com")
      refute Host.covers?("*.example.com", "example.com")
      refute Host.covers?("*.example.com", "a.b.example.com")
      refute Host.covers?("api.example.com", "*.example.com")
      refute Host.covers?("*.example.com", "*")
    end

    test "* and wildcards over one label are broad" do
      assert Host.broad?("*") and Host.broad?("*.com")
      refute Host.broad?("*.example.com") or Host.broad?("api.example.com")
    end
  end

  describe "composing a policy" do
    test "each host and port is written once, by the source with precedence; patterns never tie" do
      fixed = [
        {%{type: "bree", name: "model API"}, %{https: %{hostnames: ["api.anthropic.com"]}}},
        {%{type: "secret", name: "npm"},
         %{
           https: %{
             hostnames: ["registry.npmjs.org"],
             effects: %{replace_headers: [%{header: "A", credential_uri: "u"}]}
           }
         }}
      ]

      plain = [
        {%{type: "preset", name: "package-registries"},
         %{hosts: ["registry.npmjs.org", "pypi.org"], ports: [443], mode: "passthrough"}},
        {%{type: "baseline"}, %{hosts: ["*.example.com"], ports: [443], mode: "inspect"}},
        {%{type: "environment"},
         %{hosts: ["api.example.com", "pypi.org"], ports: [443, 8443], mode: "inspect"}},
        {%{type: "grant"}, %{hosts: ["api.example.com"], ports: [443], mode: "passthrough"}}
      ]

      {:ok, %{rules: rules, shadowed: shadowed}} = Policy.compose(fixed, plain)

      keys = Enum.flat_map(rules, &Policy.keys/1)
      assert length(keys) == length(Enum.uniq(keys)), "two rules tie: #{inspect(keys)}"

      # The secret keeps its credential; the preset's passthrough for that host is shadowed.
      assert %{host: "registry.npmjs.org", port: 443, by: %{type: "secret"}} =
               Enum.find(shadowed, &(&1.host == "registry.npmjs.org"))

      # The baseline holds pypi.org:443, so the environment adds only its other port.
      assert %{host: "pypi.org", port: 443, by: %{type: "preset"}} =
               Enum.find(shadowed, &(&1.host == "pypi.org"))

      assert Enum.any?(
               rules,
               &match?(%{tls_passthrough: %{hostnames: ["pypi.org"], ports: [443]}}, &1)
             )

      assert Enum.any?(rules, &match?(%{https: %{hostnames: ["pypi.org"], ports: [8443]}}, &1))

      # A more specific pattern is a separate rule, not a tie; the environment beats the grant.
      assert Enum.any?(rules, &match?(%{https: %{hostnames: ["*.example.com"]}}, &1))

      assert %{host: "api.example.com", port: 443, by: %{type: "environment"}} =
               Enum.find(shadowed, &(&1.source.type == "grant"))
    end

    test "hosts with the same mode and ports share a rule, and a policy over Substrate's limit fails" do
      plain = [
        {%{type: "baseline"},
         %{hosts: ["a.example.com", "b.example.com"], ports: [443], mode: "inspect"}},
        {%{type: "baseline"}, %{hosts: ["c.example.com"], ports: [443], mode: "inspect"}}
      ]

      assert {:ok,
              %{
                rules: [
                  %{
                    https: %{
                      hostnames: ["a.example.com", "b.example.com", "c.example.com"],
                      ports: [443]
                    }
                  }
                ]
              }} =
               Policy.compose([], plain)

      many =
        for i <- 1..257,
            do: {%{type: "grant"}, %{hosts: ["h#{i}.example.com"], ports: [i], mode: "inspect"}}

      assert {:error, "the egress policy would have 257 rules" <> _} = Policy.compose([], many)
    end
  end

  describe "defaults" do
    test "a new organization's task and run agents reach the package registries; front agents don't",
         ctx do
      task_rules = elem(rules(ctx, ctx.task_agent), 2)
      run_rules = elem(rules(ctx, ctx.run), 2)
      front_rules = elem(rules(ctx, ctx.front), 2)

      for host <-
            ~w(registry.npmjs.org pypi.org files.pythonhosted.org rubygems.org index.crates.io proxy.golang.org repo1.maven.org) do
        assert {:tls_passthrough, [443]} = kind_of(task_rules, host)
        assert host in hostnames(run_rules)
        refute host in hostnames(front_rules)
      end
    end

    test "creating an organization adds the preset rule" do
      user =
        Repo.system(fn ->
          user = Repo.insert!(%Bree.People.User{name: "Root"})

          Repo.insert!(%Bree.People.InstanceAdmin{
            user_id: user.id,
            granted_at: DateTime.utc_now()
          })

          user
        end)

      stub(Bree.SubstrateMock, :create_atespace, fn _ ->
        {:error, Bree.Substrate.Error.new(:unavailable, "no")}
      end)

      {:ok, org, :created} = Bree.Organizations.create(user, %{"name" => "New", "slug" => "new"})

      assert [%Rule{preset: "package-registries", kinds: ["task", "run"], repositories: []}] =
               Network.rules(org.id)
    end
  end

  describe "baseline rules" do
    test "apply to their kinds and repositories, and re-apply to running sandboxes", ctx do
      test = self()

      stub(Bree.SubstrateMock, :put_egress_policy, fn "bree-acme", sandbox, rules ->
        send(test, {:policy, sandbox, rules})
        {:ok, %{}}
      end)

      {:ok, rule} =
        Repo.with_org(ctx.org.id, fn ->
          Network.add_rule(ctx.scope, %{
            "hosts" => ["api.stripe.com", "*.stripe.network"],
            "kinds" => ["task", "front"],
            "repositories" => ["acme/api"]
          })
        end)

      assert rule.mode == "inspect" and rule.ports == [443]
      assert_received {:policy, "task-1", task_rules}
      assert_received {:policy, "front-1", front_rules}
      assert_received {:policy, "run-1", _}
      assert {:https, [443]} = kind_of(task_rules, "*.stripe.network")
      # A rule limited to repositories never reaches a front agent, which works in none.
      refute "*.stripe.network" in hostnames(front_rules)

      {:ok, _} = Repo.with_org(ctx.org.id, fn -> Network.remove_rule(ctx.scope, rule.id) end)
      assert_received {:policy, "task-1", task_rules}
      refute "*.stripe.network" in hostnames(task_rules)

      [event] =
        Repo.with_org(ctx.org.id, fn ->
          Repo.all(from e in Bree.Audit.Event, where: e.action == "network.rule_removed")
        end)

      assert event.data["hosts"] == ["api.stripe.com", "*.stripe.network"]
    end

    test "* opens every host only when said explicitly; owners only; Bree's own hosts can't be named",
         ctx do
      Repo.with_org(ctx.org.id, fn ->
        assert {:error, {:invalid, "* opens every host" <> _}} =
                 Network.add_rule(ctx.scope, %{"hosts" => ["*"], "mode" => "passthrough"})

        assert {:ok, %Rule{hosts: ["*"]}} =
                 Network.add_rule(ctx.scope, %{
                   "hosts" => ["*"],
                   "mode" => "passthrough",
                   "open" => true
                 })

        assert {:error, :not_an_owner} =
                 Network.add_rule(ctx.member, %{"hosts" => ["a.example.com"]})

        assert {:error, {:invalid, "api.anthropic.com is one of Bree's own" <> _}} =
                 Network.add_rule(ctx.scope, %{"hosts" => ["api.anthropic.com"]})

        assert {:error, {:invalid, "a rule names a preset or its own hosts, not both"}} =
                 Network.add_rule(ctx.scope, %{
                   "preset" => "package-registries",
                   "hosts" => ["a.example.com"]
                 })

        assert {:error, {:unknown_repository, "acme/nope"}} =
                 Network.add_rule(ctx.scope, %{
                   "hosts" => ["a.example.com"],
                   "repositories" => ["acme/nope"]
                 })
      end)

      {:ok, _, task_rules} = rules(ctx, ctx.task_agent)
      assert {:tls_passthrough, [443]} = kind_of(task_rules, "*")
      # The model API keeps its own rule: an exact name wins over *.
      assert {:https, nil} = kind_of(task_rules, "api.anthropic.com")
    end

    test "a secret granted to agents keeps its credential for a host the baseline also names",
         ctx do
      Repo.with_org(ctx.org.id, fn ->
        {:ok, _} =
          Secrets.set(
            ctx.scope,
            "npm",
            "tok",
            %{
              "egress" => %{
                "hosts" => ["registry.npmjs.org"],
                "header" => "Authorization",
                "for" => ["agents"]
              }
            },
            grant: true
          )
      end)

      {:ok, _, rules} = rules(ctx, ctx.task_agent)
      assert [rule] = Enum.filter(rules, &("registry.npmjs.org" in hostnames([&1])))
      assert %{https: %{effects: %{replace_headers: [_]}}} = rule
    end
  end

  describe "an environment's requests" do
    test "are refused outside the ceiling when the sandbox is set up, naming the host and the setting",
         ctx do
      {:ok, _} = ceiling(ctx, [])

      assert {:error, %Bree.Agents.SetupError{code: "network_refused", message: message}} =
               rules(ctx, ctx.task_agent)

      assert message =~
               "network.allow[0].hosts[0]: api.stripe.com isn't within the organization's network ceiling"

      assert message =~ "bree network ceiling add api.stripe.com"

      {:ok, _} = ceiling(ctx, ["*.stripe.com"])
      {:ok, _, rules} = rules(ctx, ctx.task_agent)
      assert {:https, [443]} = kind_of(rules, "api.stripe.com")
    end

    test "a narrower ceiling takes them out of running sandboxes, and says so", ctx do
      test = self()
      Phoenix.PubSub.subscribe(Bree.PubSub, Bree.Activity.topic(ctx.org.id))

      stub(Bree.SubstrateMock, :put_egress_policy, fn _, sandbox, rules ->
        send(test, {:policy, sandbox, rules})
        {:ok, %{}}
      end)

      {:ok, _} = ceiling(ctx, [])
      assert_received {:policy, "task-1", rules}
      refute "api.stripe.com" in hostnames(rules)
      assert "registry.npmjs.org" in hostnames(rules)

      assert_received {:activity,
                       %{kind: "network.refused", hosts: ["api.stripe.com"], environment: "web"}}
    end

    test "a move into another build takes that build's requests", ctx do
      {:ok, _} = ceiling(ctx, ["*.example.com"])

      next = %{
        ctx.build
        | id: Ecto.UUID.generate(),
          network: %{
            "allow" => [%{"hosts" => ["a.example.com"], "ports" => [443], "mode" => "http"}]
          }
      }

      {:ok, rules, _session} =
        Repo.with_org(ctx.org.id, fn -> Provisioner.plan(ctx.task_agent, build: next) end)

      assert {:http, [443]} = kind_of(rules, "a.example.com")
      refute "api.stripe.com" in hostnames(rules)
    end

    test "fail validation outside the ceiling, beside the builder's own problems", ctx do
      envs = [
        %{
          "name" => "web",
          "problems" => [],
          "network" => %{"allow" => [%{"hosts" => ["ok.example.com", "api.stripe.com"]}]}
        },
        %{"name" => "plain", "problems" => []}
      ]

      {:ok, _} = ceiling(ctx, ["ok.example.com"])

      assert [
               %{"problems" => [%{"path" => "network.allow[0].hosts[1]", "message" => m}]},
               %{"problems" => []}
             ] =
               Network.with_ceiling(ctx.org.id, envs)

      assert m =~ "api.stripe.com isn't within the organization's network ceiling"
    end

    test "a ceiling of * needs saying so", ctx do
      assert {:error, {:invalid, "ceiling * lets every host through" <> _}} = ceiling(ctx, ["*"])
      assert {:ok, %{ceiling: ["*"]}} = ceiling(ctx, ["*"], %{"open" => true})

      assert {:error, :not_an_owner} =
               Repo.with_org(ctx.org.id, fn ->
                 Network.put_settings(ctx.member, %{"ceiling" => []})
               end)
    end
  end

  describe "a build's network section" do
    setup ctx do
      Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
      Fixtures.stub_github([])

      stub(Bree.BuilderMock, :fetch_git, fn _, _, _, _ ->
        {:ok,
         %{
           tree: String.duplicate("a", 64),
           commit: String.duplicate("c", 40),
           ref: "refs/heads/main",
           environments: ["demo"],
           digests: %{"demo" => "d-other"}
         }}
      end)

      stub(Bree.BuilderMock, :build, fn _, _, _ ->
        {:ok,
         %{
           "event" => "built",
           "image" => "img@sha256:1",
           "runtime" => %{"workspace" => %{"capabilities" => []}},
           "network" => %{
             "allow" => [%{"hosts" => ["api.stripe.com"], "ports" => [443], "mode" => "inspect"}]
           }
         }}
      end)

      ctx
    end

    test "fails the build when it asks beyond the ceiling", ctx do
      {:ok, _} = ceiling(ctx, [])
      {:ok, build} = Bree.Builds.start(ctx.scope, "acme/api", nil, "demo", follow: true)

      assert_receive {:build_event, id, %{event: "failed"}} when id == build.id, 2_000

      case Registry.lookup(Bree.Builds.Runs, build.id) do
        [{pid, _}] ->
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000

        [] ->
          :ok
      end

      failed = Bree.Builds.get(ctx.org.id, build.id)

      assert failed.error =~
               "the demo environment requests network access the organization doesn't allow"

      assert failed.error =~ "bree network ceiling add api.stripe.com"
    end
  end

  describe "grants" do
    test "an approved request for a task is in its policy until the task is cancelled", ctx do
      Repo.with_org(ctx.org.id, fn ->
        id = UUIDv7.generate()

        Repo.insert!(%Bree.Approvals.Approval{
          id: id,
          org_id: ctx.org.id,
          kind: "network_access",
          title: "Network access to files.example.com",
          agent_id: ctx.task_agent.id,
          task_id: ctx.task.id,
          principal_id: ctx.scope.principal.id,
          deciders: "owners",
          status: "approved",
          decision: "task",
          decided_by_id: ctx.scope.principal.id,
          decided_at: DateTime.utc_now(),
          expires_at: DateTime.utc_now()
        })

        Repo.insert!(%Request{
          id: id,
          org_id: ctx.org.id,
          hosts: ["files.example.com"],
          ports: [443],
          mode: "inspect",
          reason: "r"
        })
      end)

      {:ok, _, rules} = rules(ctx, ctx.task_agent)
      assert "files.example.com" in hostnames(rules)

      {:ok, view} = Network.effective(ctx.task_agent)
      grant = Enum.find(view.rules, &(&1.source.type == "grant"))
      assert grant.source.why == "approved for this task by Ada"

      assert Enum.find(view.rules, &(&1.source.type == "environment")).source.why =~
               "web environment's request"

      assert Enum.find(view.rules, &(&1.source.type == "preset")).hosts
             |> Enum.member?("pypi.org")

      test = self()

      stub(Bree.SubstrateMock, :put_egress_policy, fn _, sandbox, rules ->
        send(test, {:policy, sandbox, rules})
        {:ok, %{}}
      end)

      Repo.with_org(ctx.org.id, fn ->
        task = ctx.task |> Ecto.Changeset.change(status: "cancelled") |> Repo.update!()
        Bree.Network.Requests.task_ended(task)
      end)

      assert_received {:policy, "task-1", rules}
      refute "files.example.com" in hostnames(rules)
    end
  end
end
