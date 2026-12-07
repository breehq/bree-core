defmodule Bree.OnboardingTest do
  use Bree.DataCase, async: true

  alias Bree.{Invitations, Organizations, People, Repo}
  alias Bree.Auth.{DeviceFlow, Sessions, SetupCodes}

  defp identity(email, subject \\ nil),
    do: %{
      provider: "github",
      subject: subject || email,
      login: email |> String.split("@") |> hd(),
      name: nil,
      emails: [email]
    }

  defp sign_in_device(info, attrs) do
    {:ok, auth, %{device_code: device_code}} =
      DeviceFlow.start(Map.merge(%{"client_label" => "bree test on host"}, attrs))

    {:ok, user, _} = People.sign_in(info, setup_code_id: auth.setup_code_id)
    {:ok, _} = DeviceFlow.approve(auth, user)
    {:ok, tokens} = DeviceFlow.exchange(device_code)
    {user, tokens}
  end

  test "a fresh install: setup code, first admin, organization, invitation, second member" do
    assert SetupCodes.needed?()
    code = SetupCodes.issue()

    assert {:error, :not_invited} = People.sign_in(identity("ada@acme.test"))

    {ada, tokens} =
      sign_in_device(identity("ada@acme.test"), %{"setup_code" => String.downcase(code)})

    assert People.instance_admin?(ada)
    assert tokens.scope == "read setup"

    assert {:error, :invalid_setup_code, _} =
             DeviceFlow.start(%{"client_label" => "x", "setup_code" => code})

    {:ok, org, :created} = Organizations.create(ada, %{"name" => "Acme", "slug" => "acme"})
    assert org.atespace == "bree-acme"

    assert {:ok, ^org, :unchanged} =
             Organizations.create(ada, %{"name" => "Acme", "slug" => "acme"})

    refute SetupCodes.needed?()

    {:ok, scope} = Organizations.scope_for(ada, "acme")
    assert scope.principal.role == "owner"
    assert scope.principal.handle == "ada"

    {:ok, inv, :created, first} =
      Repo.with_org(org.id, fn -> Invitations.create(scope, %{email: "Bob@Acme.test"}) end)

    assert inv.email == "bob@acme.test"
    assert {:ok, %{id: id}, %{slug: "acme"}, inviter} = Invitations.by_token(first)
    assert is_binary(inviter)
    assert id == inv.id

    # Inviting again keeps the invitation and replaces its link.
    assert {:ok, _, :unchanged, second} =
             Repo.with_org(org.id, fn -> Invitations.create(scope, %{email: "bob@acme.test"}) end)

    assert {:error, :invalid_link} = Invitations.by_token(first)
    assert {:ok, _, _, _} = Invitations.by_token(second)

    assert {:error, :not_invited} = People.sign_in(identity("eve@evil.test"))
    {:ok, bob, :created} = People.sign_in(identity("bob@acme.test"))
    refute People.instance_admin?(bob)

    assert {:error, :not_instance_admin} =
             Organizations.create(bob, %{"name" => "B", "slug" => "b"})

    assert {:error, :not_a_member} = Organizations.scope_for(bob, "acme")

    assert [{%{id: inv_id}, %{slug: "acme"}}] = Invitations.for_user(bob)
    {:ok, {_, member}} = Invitations.accept(bob, inv_id)
    assert member.role == "member"
    assert {:ok, _} = Organizations.scope_for(bob, "acme")
    assert Invitations.for_user(bob) == []

    {:ok, bob_scope} = Organizations.scope_for(bob, "acme")

    assert {:error, :not_an_owner} =
             Repo.with_org(org.id, fn ->
               Invitations.create(bob_scope, %{email: "c@acme.test"})
             end)

    assert {:error, :already_member} =
             Repo.with_org(org.id, fn -> Invitations.create(scope, %{email: "bob@acme.test"}) end)

    assert {:ok, ^bob, :existing} = People.sign_in(identity("bob@acme.test"))
  end

  test "an identity whose email belongs to another user doesn't take it over" do
    code = SetupCodes.issue()
    {:ok, auth, _} = DeviceFlow.start(%{"client_label" => "x", "setup_code" => code})

    {:ok, _, :created} =
      People.sign_in(identity("ada@acme.test", "1"), setup_code_id: auth.setup_code_id)

    assert {:error, :email_taken} =
             People.sign_in(identity("ada@acme.test", "2"), setup_code_id: auth.setup_code_id)
  end

  describe "the device flow" do
    setup do
      code = SetupCodes.issue()
      {:ok, auth, _} = DeviceFlow.start(%{"client_label" => "x", "setup_code" => code})

      {:ok, user, _} =
        People.sign_in(identity("ada@acme.test"), setup_code_id: auth.setup_code_id)

      %{user: user}
    end

    test "is pending until a person decides, and a held request returns on the decision", %{
      user: user
    } do
      {:ok, auth, %{device_code: dc}} =
        DeviceFlow.start(%{"client_label" => "bree on laptop", "scopes" => ["write"]})

      assert auth.scopes == ["read", "write"]
      assert {:error, :authorization_pending} = DeviceFlow.exchange(dc)

      test = self()
      Task.start(fn -> send(test, {:result, DeviceFlow.exchange(dc, 5)}) end)
      Process.sleep(100)
      {:ok, _} = DeviceFlow.approve(auth, user)

      assert_receive {:result,
                      {:ok, %{access_token: "bree_at_" <> _, refresh_token: "bree_rt_" <> _}}},
                     2_000

      assert {:error, :invalid_grant} = DeviceFlow.exchange(dc)
    end

    test "a held request returns on the decision even when nobody announced it", %{user: user} do
      {:ok, auth, %{device_code: dc}} = DeviceFlow.start(%{"client_label" => "x"})
      test = self()
      Task.start(fn -> send(test, {:result, DeviceFlow.exchange(dc, 20)}) end)
      Process.sleep(100)

      Repo.system(fn ->
        Repo.update_all(from(a in Bree.Auth.DeviceAuthorization, where: a.id == ^auth.id),
          set: [status: "denied", user_id: user.id, decided_at: DateTime.utc_now()]
        )
      end)

      assert_receive {:result, {:error, :access_denied}}, 2_000
    end

    test "a denial is final", %{user: user} do
      {:ok, auth, %{device_code: dc}} = DeviceFlow.start(%{"client_label" => "x"})
      {:ok, _} = DeviceFlow.deny(auth, user)
      assert {:error, :access_denied} = DeviceFlow.exchange(dc)
      assert {:error, :expired_token} = DeviceFlow.approve(auth, user)
    end

    test "rejects unknown scopes and codes" do
      assert {:error, :invalid_scope, _} =
               DeviceFlow.start(%{"client_label" => "x", "scopes" => ["root"]})

      assert {:error, :invalid_request, _} = DeviceFlow.start(%{"scopes" => []})
      assert {:error, :invalid_grant} = DeviceFlow.exchange("bree_dc_nope")
      assert {:error, :not_found} = DeviceFlow.pending("BCDF-GHJK")
    end
  end

  test "refresh tokens rotate, and reusing an old one revokes the session" do
    code = SetupCodes.issue()
    {ada, tokens} = sign_in_device(identity("ada@acme.test"), %{"setup_code" => code})

    assert {:ok, _, ^ada} = Sessions.authenticate(tokens.access_token)
    {:ok, fresh} = Sessions.refresh(tokens.refresh_token)
    assert :error = Sessions.authenticate(tokens.access_token)
    assert {:ok, _, _} = Sessions.authenticate(fresh.access_token)

    assert {:error, :invalid_grant} = Sessions.refresh(tokens.refresh_token)
    assert :error = Sessions.authenticate(fresh.access_token)
    assert {:error, :invalid_grant} = Sessions.refresh(fresh.refresh_token)
    assert Sessions.list(ada) == []
  end
end
