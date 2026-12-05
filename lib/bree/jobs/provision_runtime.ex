defmodule Bree.Jobs.ProvisionRuntime do
  @moduledoc """
  Builds an organization's runtime from the sandbox spec with `digest`
  (ADR 0012): makes sure its atespace exists, creates the template named
  after the spec, and waits for its golden snapshot, looking again every few
  seconds. One at a time per organization and spec.
  """
  use Oban.Worker,
    queue: :provisioning,
    max_attempts: 5,
    unique: [
      period: :infinity,
      keys: [:org_id, :digest],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  require Logger
  alias Bree.{Audit, Jobs, Repo, Runtimes, Substrate}
  alias Bree.Accounts.Organization

  @deadline_s 15 * 60

  def for(%Organization{id: org_id}, digest), do: new(%{org_id: org_id, digest: digest})

  @impl true
  def perform(%Oban.Job{args: %{"org_id" => org_id, "digest" => digest}} = job) do
    Jobs.in_org(job, fn ->
      org = Repo.get!(Organization, org_id)

      case Runtimes.Spec.current() do
        {:ok, %{digest: ^digest} = spec} ->
          if job.attempt == 1,
            do: create(org, spec, job),
            else: poll(org, spec, job, false)

        # The install's spec changed: the sweep provisions the new one.
        {:ok, _other} ->
          :ok

        {:error, error} ->
          fail(org, error)
      end
    end)
  end

  defp create(org, spec, job) do
    with {:ok, :ok} <- Substrate.create_atespace(org.atespace),
         {:ok, :ok} <- Substrate.create_actor_template(org.atespace, spec.name, spec.template) do
      poll(org, spec, job, true)
    else
      {:error, e} -> fail(org, message(e))
    end
  end

  defp poll(org, spec, job, created?) do
    case Substrate.get_actor_template(org.atespace, spec.name) do
      {:ok, %{golden_tag: tag}} when is_binary(tag) ->
        Runtimes.mark_ready(org.id, org.id, spec.name, spec.digest)

        Audit.record!(org.id, "template.ready",
          data: %{template: spec.name, for: "front runtime"}
        )

        :ok

      {:ok, %{error: error}} when is_binary(error) ->
        fail(org, "the sandbox template failed to build: #{error}")

      # A job that stopped before it created the template starts over.
      {:error, %Substrate.Error{code: :not_found}} when not created? ->
        create(org, spec, job)

      result ->
        with {:error, e} <- result,
             do: Logger.warning("checking #{org.atespace}/#{spec.name}: #{message(e)}")

        if DateTime.diff(DateTime.utc_now(), job.inserted_at) > @deadline_s,
          do:
            fail(org, "the sandbox template wasn't ready after #{div(@deadline_s, 60)} minutes"),
          else: {:snooze, poll_s()}
    end
  end

  defp fail(org, error) do
    Logger.error("front runtime of #{org.slug}: #{error}")
    Runtimes.mark_failed(org.id, org.id, error)

    Audit.record!(org.id, "template.failed",
      outcome: "error",
      data: %{error: error, for: "front runtime"}
    )

    :ok
  end

  defp poll_s, do: Application.get_env(:bree, Bree.Runtimes)[:poll_s] || 3

  defp message(e) when is_binary(e), do: e
  defp message(%{message: m}), do: m
  defp message(e), do: inspect(e)
end
