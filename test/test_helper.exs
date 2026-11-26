Mox.defmock(Bree.SubstrateMock, for: Bree.Substrate)
Mox.defmock(Bree.RunnerMock, for: Bree.Runner)

ExUnit.start(exclude: [:substrate])
Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, :manual)
