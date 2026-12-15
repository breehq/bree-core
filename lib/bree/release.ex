defmodule Bree.Release do
  @moduledoc """
  Tasks a release runs without Mix, beside a live server or before one starts:
  `bin/bree eval Bree.Release.migrate` and `bin/bree eval Bree.Release.setup_code`.
  """

  @app :bree

  def migrate do
    Application.load(@app)

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  @doc "Issues a setup code (ADR 0011) and prints it; it retires unused ones."
  def setup_code do
    Application.load(@app)
    {:ok, _} = Application.ensure_all_started(:tzdata)

    {:ok, code, _} =
      Ecto.Migrator.with_repo(Bree.Repo.Postgres, fn _ -> Bree.Auth.SetupCodes.issue() end)

    IO.puts("Setup code (works once, for 24 hours): #{code}")
    IO.puts("Use it with: bree auth signup --server <URL> --setup-code #{code}")
  end
end
