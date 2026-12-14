defmodule Bree.SecretsTest do
  use Bree.DataCase, async: true

  alias Bree.{Agents, Credentials, Models, Repo, Scope, Secrets}
  alias Bree.Secrets.Secret

  defp org(slug) do
    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: slug, slug: slug, atespace: "bree-" <> slug})

    Repo.with_org(org.id, fn ->
      {:ok, owner} = Bree.Fixtures.create_principal(org, %{kind: "human", handle: "o", name: "O"})
      owner = owner |> Ecto.Changeset.change(role: "owner") |> Repo.update!()

      {:ok, member} =
        Bree.Fixtures.create_principal(org, %{kind: "human", handle: "m", name: "M"})

      member = member |> Ecto.Changeset.change(role: "member") |> Repo.update!()
      %{org: org, owner: Scope.new(org, owner), member: Scope.new(org, member)}
    end)
  end

  setup do
    %{acme: org("acme"), other: org("other")}
  end

  test "secrets are sealed per organization and name", %{acme: a, other: o} do
    Repo.with_org(a.org.id, fn ->
      {:ok, secret} =
        Secrets.put(a.owner, "anthropic", "anthropic_api_key", "sk-ant-api03-secret")

      refute secret.ciphertext =~ "sk-ant-api03-secret"
      assert {:ok, "sk-ant-api03-secret", _} = Secrets.reveal(a.org.id, "anthropic")

      {:ok, _} = Secrets.put(a.owner, "openai", "openai_api_key", "sk-other")
      stolen = Secrets.get(a.org.id, "anthropic").ciphertext
      Repo.update_all(from(s in Secret, where: s.name == "openai"), set: [ciphertext: stolen])
      assert {:error, :undecryptable} = Secrets.reveal(a.org.id, "openai")
    end)

    Repo.with_org(o.org.id, fn ->
      {:ok, _} = Secrets.put(o.owner, "anthropic", "anthropic_api_key", "sk-ant-api03-theirs")
      assert {:ok, "sk-ant-api03-theirs", _} = Secrets.reveal(o.org.id, "anthropic")
      assert {:error, :not_found} = Secrets.reveal(a.org.id, "anthropic")
    end)
  end

  test "model credentials: owners only, kind from the credential's shape", %{acme: a} do
    Repo.with_org(a.org.id, fn ->
      assert {:error, :not_an_owner} = Secrets.set(a.member, "anthropic", "sk-ant-oat01-x", nil)

      assert {:error, :unrecognized_credential} =
               Secrets.set(a.owner, "anthropic", "hunter2", nil)

      assert {:error, :model_grant} =
               Secrets.set(a.owner, "anthropic", nil, %{"mount" => true}, grant: true)

      assert {:ok, %{kind: "anthropic_oauth_token"}} =
               Secrets.set(a.owner, "anthropic", " sk-ant-oat01-x\n", nil)

      assert {:ok, %{kind: "anthropic_api_key", version: 2}} =
               Secrets.set(a.owner, "anthropic", "sk-ant-api03-y", nil)

      assert [%{name: "anthropic", kind: "anthropic_api_key"}] = Models.list(a.owner)

      assert {:ok, "anthropic_api_key",
              %{https: %{effects: %{replace_headers: [%{header: "x-api-key"}]}}}} =
               Models.access(a.org.id, "claude-code")

      assert {:error,
              %Bree.Agents.SetupError{
                code: "no_model_access",
                message: "the organization has no openai credential" <> _
              }} =
               Models.access(a.org.id, "codex")
    end)
  end

  describe "an organization's own secrets (ADR 0025)" do
    test "owners set them; each value is a new version; a grant alone keeps it", %{acme: a} do
      Repo.with_org(a.org.id, fn ->
        assert {:error, :not_an_owner} = Secrets.set(a.member, "npm", "tok", nil)
        assert {:error, :unrecognized_credential} = Secrets.set(a.owner, "anthropic", "x", nil)
        assert {:error, :invalid_name} = Secrets.set(a.owner, "Bad Name", "x", nil)

        assert {:error, :no_value} =
                 Secrets.set(a.owner, "npm", nil, %{"mount" => true}, grant: true)

        assert {:ok, %{version: 1, grant: nil}} = Secrets.set(a.owner, "npm", "tok-1", nil)
        assert {:ok, %{version: 2}} = Secrets.set(a.owner, "npm", "tok-2", nil)

        grant = %{
          "egress" => %{
            "hosts" => ["NPM.pkg.github.com"],
            "header" => "Authorization",
            "prefix" => "Bearer ",
            "for" => ["builds"]
          },
          "refs" => "any"
        }

        assert {:ok, %{version: 2, grant: g}} =
                 Secrets.set(a.owner, "npm", nil, grant, grant: true)

        assert g == %{
                 "egress" => %{
                   "hosts" => ["npm.pkg.github.com"],
                   "header" => "Authorization",
                   "prefix" => "Bearer ",
                   "for" => ["builds"]
                 },
                 "refs" => "any"
               }

        assert {:ok, %{version: 3, grant: ^g}} = Secrets.set(a.owner, "npm", "tok-3", nil)
        assert {:ok, "tok-3", _} = Secrets.reveal(a.org.id, "npm")
        assert ["npm"] = Enum.map(Secrets.own(a.owner), & &1.name)

        actions =
          Repo.all(
            from e in Bree.Audit.Event,
              where: e.action in ["secret.set", "secret.granted"],
              select: e.action
          )

        assert Enum.frequencies(actions) == %{"secret.set" => 3, "secret.granted" => 1}
        refute Enum.any?(Repo.all(Bree.Audit.Event), &(inspect(&1.data) =~ "tok-"))
      end)
    end

    test "grants are checked", %{acme: a} do
      Repo.with_org(a.org.id, fn ->
        bad = [
          {%{"mount" => true, "refs" => "any"}, "only to trusted builds"},
          {%{"egress" => %{"hosts" => ["*"], "header" => "X-Token", "for" => ["builds"]}},
           "invalid entry"},
          {%{"egress" => %{"hosts" => ["10.0.0.1"], "header" => "X-Token", "for" => ["builds"]}},
           "invalid entry"},
          {%{
             "egress" => %{"hosts" => ["a.example.com"], "header" => "Host", "for" => ["builds"]}
           }, "can't be Host"},
          {%{
             "egress" => %{
               "hosts" => ["a.example.com"],
               "header" => "X",
               "username" => "u",
               "for" => ["builds"]
             }
           }, "not both"},
          {%{"egress" => %{"hosts" => ["a.example.com"], "for" => ["builds"]}}, "not both"},
          {%{"egress" => %{"hosts" => ["a.example.com"], "header" => "X"}},
           "builds, agents, extensions"},
          {%{"egress" => %{"hosts" => ["a.example.com"], "header" => "X", "for" => ["people"]}},
           "invalid entry"},
          {%{"egress" => %{"hosts" => ["a.example.com"], "username" => "u", "for" => ["agents"]}},
           "carry a header"},
          {%{
             "egress" => %{"hosts" => ["api.anthropic.com"], "header" => "X", "for" => ["agents"]}
           }, "model provider"},
          {%{"images" => %{"registries" => ["ghcr.io"]}}, "username is required"},
          {%{"repositories" => ["acme/nope"]}, "acme/nope"},
          {%{"sudo" => true}, "unknown grant field sudo"}
        ]

        for {grant, message} <- bad do
          result = Secrets.set(a.owner, "s", "v", grant, grant: true)

          case result do
            {:error, {:invalid_grant, m}} -> assert m =~ message
            {:error, {:unknown_repository, p}} -> assert p =~ message
          end
        end

        assert {:error, {:invalid_grant, "a secret sent at egress must be text on one line"}} =
                 Secrets.set(
                   a.owner,
                   "s",
                   "two\nlines",
                   %{
                     "egress" => %{
                       "hosts" => ["a.example.com"],
                       "header" => "X-Token",
                       "for" => ["builds"]
                     }
                   },
                   grant: true
                 )

        assert Secrets.own(a.owner) == []
      end)
    end

    test "grants say which builds get a secret", %{acme: a} do
      alias Bree.Secrets.Grant

      {:ok, mount} = Grant.normalize(%{"mount" => true, "repositories" => ["acme/api"]})
      assert Grant.allows?(mount, :mount, "acme/api", true)
      refute Grant.allows?(mount, :mount, "acme/api", false)
      refute Grant.allows?(mount, :mount, "acme/web", true)
      refute Grant.allows?(mount, :egress, "acme/api", true)

      {:ok, egress} =
        Grant.normalize(%{
          "egress" => %{"hosts" => ["*.example.com"], "username" => "ci", "for" => ["builds"]},
          "refs" => "any"
        })

      assert Grant.allows?(egress, :egress, "acme/web", false)
      refute Grant.allows?(egress, :mount, "acme/web", true)
      assert {"Authorization", "Basic " <> b} = Grant.header(egress["egress"], "pw")
      assert Base.decode64!(b) == "ci:pw"
      refute Grant.allows?(nil, :mount, "acme/api", true)
      _ = a
    end
  end

  describe "resolving credentials for bree-egress" do
    setup %{acme: a} do
      agent =
        Repo.with_org(a.org.id, fn ->
          {:ok, _} = Secrets.set(a.owner, "anthropic", "sk-ant-api03-live", nil)

          conv =
            Repo.insert!(%Bree.Conversations.Conversation{
              org_id: a.org.id,
              created_by_id: a.owner.principal.id
            })

          Agents.create_agent!(a.org, conv.id, "task")
        end)

      %{
        agent: agent,
        sandbox: "spiffe://substrate-actor.local/actor/bree-acme/#{agent.sandbox_name}"
      }
    end

    test "a short-lived agent an extension runs gets the model credential too", %{acme: a} do
      run =
        Repo.with_org(a.org.id, fn ->
          conv =
            Repo.insert!(%Bree.Conversations.Conversation{
              org_id: a.org.id,
              created_by_id: a.owner.principal.id
            })

          Agents.create_agent!(a.org, conv.id, "run")
        end)

      sandbox = "spiffe://substrate-actor.local/actor/bree-acme/#{run.sandbox_name}"

      assert {:ok, "sk-ant-api03-live"} =
               Credentials.resolve(Models.credential_uri(a.org.id, "anthropic"), sandbox)
    end

    test "an agent gets its own organization's credential, and nothing else", %{
      acme: a,
      other: o,
      sandbox: sandbox
    } do
      assert {:ok, "sk-ant-api03-live"} =
               Credentials.resolve(Models.credential_uri(a.org.id, "anthropic"), sandbox)

      assert {:error, :forbidden} =
               Credentials.resolve(Models.credential_uri(o.org.id, "anthropic"), sandbox)

      assert {:error, :forbidden} =
               Credentials.resolve(Models.credential_uri(a.org.id, "github"), sandbox)

      assert {:error, :forbidden} =
               Credentials.resolve(Models.credential_uri(a.org.id, "openai"), sandbox)

      stranger = "spiffe://substrate-actor.local/actor/bree-acme/t-nobody"

      assert {:error, :forbidden} =
               Credentials.resolve(Models.credential_uri(a.org.id, "anthropic"), stranger)

      assert {:error, :invalid} = Credentials.resolve("ate-secret://k8s.io/default/x/y", sandbox)

      assert {:error, :invalid} =
               Credentials.resolve(
                 Models.credential_uri(a.org.id, "anthropic"),
                 "spiffe://cluster.local/ns/x/sa/y"
               )

      outcomes =
        Repo.with_org(a.org.id, fn ->
          Repo.all(
            from e in Bree.Audit.Event,
              where: e.action == "credential.resolved",
              order_by: e.id,
              select: e.outcome
          )
        end)

      assert outcomes == ["ok", "denied", "denied", "denied"]
    end
  end
end
