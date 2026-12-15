defmodule Bree.Fixtures do
  @moduledoc "Test data built the way the product builds it: users, memberships and signed-in sessions."
  alias Bree.Repo
  alias Bree.Accounts.Principal
  alias Bree.Auth.Sessions
  alias Bree.People.{User, UserEmail}

  @doc "An organization, created directly."
  def create_organization(attrs) do
    Repo.system(fn ->
      %Bree.Accounts.Organization{}
      |> Bree.Accounts.Organization.changeset(attrs)
      |> Repo.insert()
    end)
  end

  @doc "A principal of `org` without a user, such as an agent's."
  def create_principal(%Bree.Accounts.Organization{id: org_id}, attrs) do
    %Principal{org_id: org_id} |> Principal.changeset(attrs) |> Repo.insert()
  end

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

  @doc "The install's GitHub App (client id `Iv1.test`, client secret `cs-test`)."
  def github_app!(created_by_id \\ nil) do
    app =
      Repo.system(fn ->
        Repo.get_by(Bree.GitApp, provider: "github") ||
          Repo.insert!(%Bree.GitApp{
            provider: "github",
            host: "github.com",
            app_id: "42",
            slug: "bree-test",
            name: "Bree test",
            client_id: "Iv1.test",
            owner: "acme",
            html_url: "https://github.com/apps/bree-test",
            created_by_id: created_by_id
          })
      end)

    :ok = Bree.InstanceSecrets.put("git.github.github.com.client_secret", "cs-test", nil)
    app
  end

  @doc """
  The install's GitHub App, a connection of `org` to the `acme` account and its
  repository `acme/api` (id 555), connected by `owner`. Returns the repository.
  """
  def github!(org, owner) do
    alias Bree.Git.{Connection, Repository}

    github_app!(owner.user_id)

    pem = JOSE.JWK.generate_key({:rsa, 2048}) |> JOSE.JWK.to_pem() |> elem(1)
    Bree.InstanceSecrets.put("git.github.github.com.private_key", pem, nil)

    Repo.with_org(org.id, fn ->
      conn =
        Repo.insert!(%Connection{
          org_id: org.id,
          provider: "github",
          host: "github.com",
          external_id: "7",
          account: "acme",
          created_by_id: owner.id
        })

      Repo.insert!(%Repository{
        org_id: org.id,
        connection_id: conn.id,
        provider: "github",
        host: "github.com",
        external_id: "555",
        path: "acme/api",
        default_branch: "main"
      })
    end)
  end

  @doc "Links `user`'s GitHub account `login` (account id `subject`, else the login); its token is `ghu_<login>`."
  def link_github!(user, login, subject \\ nil) do
    {:ok, _} =
      Bree.Git.link(
        user.id,
        Bree.GitProviders.GitHub,
        %{provider: "github", subject: subject || login, login: login, name: nil, emails: []},
        %{access: "ghu_" <> login, access_expires_at: nil, refresh: nil, refresh_expires_at: nil}
      )

    :ok
  end

  @doc """
  Answers GitHub's API for `github!/2`'s repository: installation tokens, and
  read access for the logins in `readers`. `pulls` maps pull request numbers
  to their head branch.
  """
  def stub_github(readers, pulls \\ %{}) do
    Req.Test.stub(Bree.GitProviders.GitHub.App, fn conn ->
      login =
        case Plug.Conn.get_req_header(conn, "authorization") do
          ["Bearer ghu_" <> login] -> login
          _ -> nil
        end

      case {conn.method, conn.request_path} do
        {"POST", "/app/installations/" <> _} ->
          conn
          |> Plug.Conn.put_status(201)
          |> Req.Test.json(%{token: "ghs_inst", expires_at: "x"})

        {"GET", "/repositories/555"} when login != nil ->
          Req.Test.json(conn, %{id: 555, permissions: %{pull: login in readers}})

        {"GET", "/repositories/555/pulls/" <> n} ->
          case pulls[String.to_integer(n)] do
            nil ->
              conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{message: "Not Found"})

            head ->
              Req.Test.json(conn, %{
                number: String.to_integer(n),
                html_url: "https://github.com/acme/api/pull/#{n}",
                head: %{ref: head, repo: %{id: 555}}
              })
          end

        _ ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{message: "Not Found"})
      end
    end)
  end

  @doc "A signed-in session's access token for `user`."
  def token!(user, scopes \\ ~w(read write setup)) do
    {:ok, _, tokens} = Sessions.create(user.id, "test", scopes)
    tokens.access_token
  end
end
