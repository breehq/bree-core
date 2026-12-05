defmodule Bree.JobsTest do
  use Bree.DataCase, async: true
  use Oban.Testing, repo: Bree.Repo.Postgres

  import ExUnit.CaptureLog
  alias Bree.Jobs

  setup do
    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Jobs", slug: "jobs-test", atespace: "jobs-test"})

    %{org: org}
  end

  test "a job is enqueued with the caller's transaction, or not at all", %{org: org} do
    job = Bree.FailingJob.new(%{org_id: org.id})

    Repo.with_org(org.id, fn ->
      Repo.transact(fn ->
        Jobs.enqueue(job)
        {:error, :rolled_back}
      end)
    end)

    refute_enqueued(worker: Bree.FailingJob)

    Repo.with_org(org.id, fn -> Repo.transact(fn -> {:ok, Jobs.enqueue(job)} end) end)
    assert_enqueued(worker: Bree.FailingJob, args: %{org_id: org.id})
  end

  test "a job's failure is logged with what it was about", %{org: org} do
    run_id = Ecto.UUID.generate()
    Jobs.enqueue(Bree.FailingJob.new(%{org_id: org.id, run_id: run_id}))

    log =
      capture_log([metadata: [:org_id, :run_id, :worker, :attempt]], fn ->
        assert %{failure: 1} = Oban.drain_queue(queue: :events)
      end)

    assert log =~ "job Bree.FailingJob failed on attempt 1 of 2; it will be tried again"
    assert log =~ "no luck"
    assert log =~ "org_id=#{org.id}"
    assert log =~ "run_id=#{run_id}"
    assert log =~ "worker=Bree.FailingJob"
  end
end
