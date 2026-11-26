defmodule Bree.Fixtures do
  @moduledoc "Test data built the way the product builds it: users, memberships and signed-in sessions."
  alias Bree.Repo
  alias Bree.Accounts.Principal
  alias Bree.Auth.Sessions
  alias Bree.People.{User, UserEmail}

  @doc "A user who is a member of `org` as `handle`. Returns `{user, principal}`."
  def member!(org, handle, role \\ "member") do
    Repo.system(fn ->
      user = Repo.insert!(%User{name: String.capitalize(handle)})

      Repo.insert!(%UserEmail{
        user_id: user.id,
        email: "#{handle}@#{org.slug}.test",
        verified_at: DateTime.utc_now()
      })

      principal =
        Repo.insert!(%Principal{
          org_id: org.id,
          kind: "human",
          handle: handle,
          name: user.name,
          user_id: user.id,
          role: role
        })

      {user, principal}
    end)
  end

  @doc "A signed-in session's access token for `user`."
  def token!(user, scopes \\ ~w(read write setup)) do
    {:ok, _, tokens} = Sessions.create(user.id, "test", scopes)
    tokens.access_token
  end
end
