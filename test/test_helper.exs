Mox.defmock(Bree.SubstrateMock, for: Bree.Substrate)
Mox.defmock(Bree.RunnerMock, for: Bree.Runner)
Mox.defmock(Bree.BuilderMock, for: Bree.Builder)
Mox.defmock(Bree.TokenReviewMock, for: Bree.Kube.TokenReview)

# Tests tagged `dist_tls: :only` need a VM distributing over TLS: bin/test-dist-tls.
tls_only = if Bree.TestCluster.tls?(), do: [], else: [dist_tls: :only]
# Golden workflow tests need the extensions repository built: mix test --only golden.
ExUnit.start(exclude: [:substrate, :golden | tls_only])

# What the node owns starts once the database has answered.
Enum.find(1..600, fn _ -> Bree.Instance.live?() or (Process.sleep(50) && false) end) ||
  raise "this node's instance never started"

Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, :manual)
