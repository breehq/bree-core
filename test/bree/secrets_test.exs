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
      assert {:error, :not_an_owner} = Models.set(a.member, "anthropic", "sk-ant-oat01-x")
      assert {:error, :unrecognized_credential} = Models.set(a.owner, "anthropic", "hunter2")
      assert {:error, :unknown_provider} = Models.set(a.owner, "mistral", "sk-x")

      assert {:ok, %{kind: "anthropic_oauth_token"}} =
               Models.set(a.owner, "anthropic", " sk-ant-oat01-x\n")

      assert {:ok, %{kind: "anthropic_api_key"}} =
               Models.set(a.owner, "anthropic", "sk-ant-api03-y")

      assert [%{name: "anthropic", kind: "anthropic_api_key"}] = Models.list(a.owner)

      assert {:ok, "anthropic_api_key",
              %{https: %{effects: %{replace_headers: [%{header: "x-api-key"}]}}}} =
               Models.access(a.org.id, "claude-code")

      assert {:error, "the organization has no openai credential" <> _} =
               Models.access(a.org.id, "codex")
    end)
  end

  describe "resolving credentials for bree-egress" do
    setup %{acme: a} do
      agent =
        Repo.with_org(a.org.id, fn ->
          {:ok, _} = Models.set(a.owner, "anthropic", "sk-ant-api03-live")

          conv =
            Repo.insert!(%Bree.Conversations.Conversation{
              org_id: a.org.id,
              created_by_id: a.owner.principal.id
            })

          Agents.create_agent!(a.org, conv.id, "task")
        end)

      %{agent: agent, actor: "spiffe://substrate-actor.local/actor/bree-acme/#{agent.actor_name}"}
    end

    test "an agent gets its own organization's credential, and nothing else", %{
      acme: a,
      other: o,
      actor: actor
    } do
      assert {:ok, "sk-ant-api03-live"} =
               Credentials.resolve(Models.credential_uri(a.org.id, "anthropic"), actor)

      assert {:error, :forbidden} =
               Credentials.resolve(Models.credential_uri(o.org.id, "anthropic"), actor)

      assert {:error, :forbidden} =
               Credentials.resolve(Models.credential_uri(a.org.id, "github"), actor)

      assert {:error, :not_found} =
               Credentials.resolve(Models.credential_uri(a.org.id, "openai"), actor)

      stranger = "spiffe://substrate-actor.local/actor/bree-acme/t-nobody"

      assert {:error, :forbidden} =
               Credentials.resolve(Models.credential_uri(a.org.id, "anthropic"), stranger)

      assert {:error, :invalid} = Credentials.resolve("ate-secret://k8s.io/default/x/y", actor)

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
