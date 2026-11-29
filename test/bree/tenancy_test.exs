defmodule Bree.TenancyTest do
  use Bree.DataCase, async: true

  alias Bree.{Repo}
  alias Bree.Accounts.Principal
  alias Bree.Conversations.Conversation
  alias Bree.Repo.ScopeError

  setup do
    {:ok, acme} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {:ok, other} =
      Bree.Fixtures.create_organization(%{name: "Other", slug: "other", atespace: "other"})

    ada = Repo.with_org(acme.id, fn -> human!(acme, "ada") end)
    eve = Repo.with_org(other.id, fn -> human!(other, "eve") end)
    %{acme: acme, other: other, ada: ada, eve: eve}
  end

  defp human!(org, handle) do
    {:ok, p} = Bree.Fixtures.create_principal(org, %{kind: "human", handle: handle, name: handle})
    p
  end

  test "a query sees only its organization's rows, even without a filter", ctx do
    assert [%{handle: "ada"}] = Repo.with_org(ctx.acme.id, fn -> Repo.all(Principal) end)
    assert nil == Repo.with_org(ctx.acme.id, fn -> Repo.get(Principal, ctx.eve.id) end)
    assert [_, _] = Repo.system(fn -> Repo.all(Principal) end)
  end

  test "a row can't be written into another organization", ctx do
    assert_raise Postgrex.Error, ~r/row-level security/, fn ->
      Repo.with_org(ctx.acme.id, fn ->
        Repo.insert!(%Principal{org_id: ctx.other.id, kind: "human", handle: "mal", name: "Mal"})
      end)
    end
  end

  test "a row can't reference a row in another organization, even in system scope", ctx do
    assert_raise Ecto.ConstraintError, ~r/conversations_created_by_id_fkey/, fn ->
      Repo.system(fn ->
        Repo.insert!(%Conversation{org_id: ctx.acme.id, created_by_id: ctx.eve.id})
      end)
    end
  end

  test "a call without a scope raises" do
    assert_raise ScopeError, ~r/no organization scope/, fn -> Repo.all(Principal) end
  end

  test "a transaction can't switch organizations", ctx do
    assert_raise ScopeError, ~r/inside a transaction/, fn ->
      Repo.with_org(ctx.acme.id, fn ->
        Repo.transact(fn ->
          Repo.with_org(ctx.other.id, fn -> Repo.all(Principal) end)
        end)
      end)
    end
  end

  test "a failed transaction returns its own error", ctx do
    assert {:error, :nope} =
             Repo.with_org(ctx.acme.id, fn ->
               Repo.transact(fn ->
                 human!(ctx.acme, "bob")
                 {:error, :nope}
               end)
             end)

    assert [%{handle: "ada"}] = Repo.with_org(ctx.acme.id, fn -> Repo.all(Principal) end)
  end

  test "a constraint error comes back as an error, not a crash", ctx do
    assert {:error, %Ecto.Changeset{}} =
             Repo.with_org(ctx.acme.id, fn ->
               Bree.Fixtures.create_principal(ctx.acme, %{
                 kind: "human",
                 handle: "ada",
                 name: "Ada"
               })
             end)
  end

  test "the core's role is subject to row-level security on every tenant table" do
    assert :ok = Bree.Repo.Guard.check!()
  end
end
