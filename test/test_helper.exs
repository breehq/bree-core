Mox.defmock(Bree.SubstrateMock, for: Bree.Substrate)

ExUnit.start(exclude: [:substrate])
Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo, :manual)
