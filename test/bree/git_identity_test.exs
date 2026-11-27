defmodule Bree.GitIdentityTest do
  use Bree.DataCase, async: true

  alias Bree.{Accounts, Fixtures, GitIdentity, Repo}
  alias Bree.Accounts.Principal
  alias Bree.People.Identity

  setup do
    {:ok, org} =
      Accounts.create_organization(%{name: "Acme", slug: "acme", atespace: "bree-acme"})

    %{org: org}
  end

  test "a person with GitHub commits with their noreply address", %{org: org} do
    {user, principal} = Fixtures.member!(org, "ada")

    assert GitIdentity.for_principal(principal) == nil

    Repo.system(fn ->
      Repo.insert!(%Identity{
        user_id: user.id,
        provider: "github",
        subject: "583231",
        login: "ada-l"
      })
    end)

    assert GitIdentity.for_principal(principal) ==
             %{name: "Ada", email: "583231+ada-l@users.noreply.github.com"}
  end

  test "a principal with no person has no identity until the GitHub App gives Bree one" do
    assert GitIdentity.for_principal(%Principal{user_id: nil, kind: "agent"}) == nil
  end
end
