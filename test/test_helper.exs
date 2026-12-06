Mox.defmock(Bree.SubstrateMock, for: Bree.Substrate)
Mox.defmock(Bree.RunnerMock, for: Bree.Runner)
Mox.defmock(Bree.BuilderMock, for: Bree.Builder)
Mox.defmock(Bree.TokenReviewMock, for: Bree.Kube.TokenReview)

# Tests tagged `dist_tls: :only` need a VM distributing over TLS: bin/test-dist-tls.
tls_only = if Bree.TestCluster.tls?(), do: [], else: [dist_tls: :only]
ExUnit.start(exclude: [:substrate | tls_only])
Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, :manual)
