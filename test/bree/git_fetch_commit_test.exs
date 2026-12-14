defmodule Bree.GitFetchCommitTest do
  use Bree.DataCase, async: false

  import Mox
  alias Bree.{Git, Repo}

  setup :set_mox_global
  setup :verify_on_exit!

  @sha "bc3be0f3521ba906b98d81953bcb63c82606f1cc"

  setup do
    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {_, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    Repo.put_org(org.id)
    %{repo: Bree.Fixtures.github!(org, ada)}
  end

  defp github(pulls, branches) do
    Req.Test.stub(Bree.GitProviders.GitHub.App, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/app/installations/" <> _} ->
          conn
          |> Plug.Conn.put_status(201)
          |> Req.Test.json(%{token: "ghs_inst", expires_at: "x"})

        {"GET", "/repositories/555/commits/" <> rest} ->
          if String.ends_with?(rest, "/pulls"),
            do: Req.Test.json(conn, pulls),
            else: Req.Test.json(conn, branches)
      end
    end)
  end

  defp builder(tips) do
    test = self()

    stub(Bree.BuilderMock, :fetch_git, fn _org, _url, ref, _cred ->
      send(test, {:fetched, ref})

      {:ok,
       %{
         tree: String.duplicate("a", 64),
         commit: Map.fetch!(tips, ref),
         ref: ref,
         environments: [],
         digests: %{}
       }}
    end)
  end

  test "a commit is fetched through the pull request whose head it is", ctx do
    github([%{"number" => 5, "head" => %{"sha" => @sha}}], [])
    builder(%{"refs/pull/5/head" => @sha})

    assert {:ok, %{commit: @sha, ref: "refs/pull/5/head"}} = Git.fetch(ctx.repo, @sha)
  end

  test "or a branch whose tip it is", ctx do
    github([], [%{"name" => "fix"}])
    builder(%{"refs/heads/fix" => @sha})

    assert {:ok, %{commit: @sha}} = Git.fetch(ctx.repo, @sha)
  end

  test "a ref that moved on since is passed over, and with none left it says so", ctx do
    github([%{"number" => 5, "head" => %{"sha" => @sha}}], [])
    builder(%{"refs/pull/5/head" => String.duplicate("d", 40)})

    assert {:error, message} = Git.fetch(ctx.repo, @sha)
    assert message =~ "points at bc3be0f3521b any more"
  end

  test "a branch name still fetches the branch", ctx do
    github([], [])
    builder(%{"main" => @sha})
    assert {:ok, _} = Git.fetch(ctx.repo, "main")
    assert_received {:fetched, "main"}
  end
end
