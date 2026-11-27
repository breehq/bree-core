defmodule Bree.GitIdentityTest do
  use Bree.DataCase, async: true

  alias Bree.{Accounts, Fixtures, GitIdentity, Repo}
  alias Bree.Accounts.Principal
  alias Bree.People.Identity

  setup do
    {:ok, org} =
      Accounts.create_organization(%{name: "Gitco", slug: "gitco", atespace: "bree-gitco"})

    %{org: org}
  end

  test "a person with GitHub commits with their noreply address", %{org: org} do
    {user, principal} = Fixtures.member!(org, "ada")

    assert GitIdentity.for_principal(principal, Bree.GitProviders.GitHub) == nil

    Repo.system(fn ->
      Repo.insert!(%Identity{
        user_id: user.id,
        provider: "github",
        subject: "583231",
        login: "ada-l"
      })
    end)

    assert GitIdentity.for_principal(principal, Bree.GitProviders.GitHub) ==
             %{name: "Ada", email: "583231+ada-l@users.noreply.github.com"}
  end

  test "an identity at another provider isn't used", %{org: org} do
    {user, principal} = Fixtures.member!(org, "bob")

    Repo.system(fn ->
      Repo.insert!(%Identity{user_id: user.id, provider: "gitlab", subject: "7", login: "bob"})
    end)

    assert GitIdentity.for_principal(principal, Bree.GitProviders.GitHub) == nil
  end

  test "a principal with no person has none until the provider's connection gives Bree one" do
    assert GitIdentity.for_principal(
             %Principal{user_id: nil, kind: "agent"},
             Bree.GitProviders.GitHub
           ) == nil
  end
end
