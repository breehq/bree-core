Mox.defmock(Bree.SubstrateMock, for: Bree.Substrate)
Mox.defmock(Bree.RunnerMock, for: Bree.Runner)
Mox.defmock(Bree.BuilderMock, for: Bree.Builder)
Mox.defmock(Bree.TokenReviewMock, for: Bree.Kube.TokenReview)

ExUnit.start(exclude: [:substrate])
Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, :manual)
