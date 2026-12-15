defmodule Bree.GitWebhooks do
  @moduledoc """
  Verified webhook deliveries from git providers (ADR 0017). Each delivery is
  taken once: providers sign the body but not a timestamp, so a replayed
  delivery is recognized by its id and dropped. A delivery through an
  installation no organization connected is ignored before anything is written:
  anyone can install a public app. A push to a branch of a connected repository
  builds the environments it changed; a pull request closed, merged or
  reopened moves its tasks' expiry (ADR 0032); a mention of Bree in an issue
  or pull request is recorded for its thread (ADR 0036).

  An installation uninstalled or suspended, or a repository taken out of it,
  changes the connection's or the repository's status. A connection that
  isn't active takes nothing else from its deliveries.
  """
  require Logger
  import Ecto.Query
  alias Bree.{Jobs, Repo}
  alias Bree.Git.{Connection, Repository}
  alias Bree.Jobs.{PullRequestChanged, Push}

  @spec receive(module, Bree.GitProvider.delivery(), binary) ::
          :accepted | :duplicate | :ignored | {:error, :malformed}
  def receive(provider, %{id: id, event: event}, body) do
    with {:ok, payload} when is_map(payload) <- Jason.decode(body) do
      meta = [provider: provider.id(), event: event, delivery: id]

      case connection(provider, payload) do
        nil ->
          Logger.info("webhook #{event} came through no connection; ignored", meta)
          :ignored

        connection ->
          record(provider, connection, id, event, payload, meta)
      end
    else
      _ -> {:error, :malformed}
    end
  end

  defp connection(provider, payload) do
    with {:ok, external_id} <- provider.delivered_through(payload) do
      Repo.system(fn ->
        Repo.one(
          from c in Connection,
            where:
              c.provider == ^provider.id() and c.host == ^provider.host() and
                c.external_id == ^external_id
        )
      end)
    else
      :none -> nil
    end
  end

  defp record(provider, connection, id, event, payload, meta) do
    # The delivery and the work it asks for are recorded together: a
    # delivery is never taken without its work being owed.
    {:ok, new?} =
      Repo.system(fn ->
        Repo.transact(fn ->
          {count, _} =
            Repo.insert_all(
              "git_webhook_deliveries",
              [
                %{
                  provider: provider.id(),
                  delivery_id: id,
                  event: event,
                  received_at: DateTime.utc_now()
                }
              ],
              on_conflict: :nothing
            )

          if count == 1 do
            Bree.Git.access_changed(connection, provider.access_changed(event, payload), id)

            if connection.status == "active" do
              enqueue(provider, connection.id, id, event, payload)

              if provider.id() == "github" do
                Bree.Events.GitHub.record(connection.id, id, event, payload)
                Bree.GitHub.Threads.record(connection, id, event, payload)
              end
            end
          end

          {:ok, count == 1}
        end)
      end)

    if new? do
      Logger.info("webhook #{event}#{action(payload)} received", meta)
      :accepted
    else
      Logger.warning("webhook #{id} was already received; dropped", meta)
      :duplicate
    end
  end

  # A push builds what changed for the branch's tasks (ADR 0022).
  defp enqueue(provider, connection, delivery_id, event, payload) do
    with {:ok, %{repository: external_id, branch: branch}} <-
           provider.pushed_branch(event, payload) do
      for repo <- repositories(provider, connection, external_id),
          do: Jobs.enqueue(Push.for(repo, provider.id(), delivery_id, branch))
    end

    with {:ok, %{repository: external_id, number: number}} <-
           provider.pull_request_changed(event, payload) do
      for repo <- repositories(provider, connection, external_id),
          do: Jobs.enqueue(PullRequestChanged.for(repo, provider.id(), delivery_id, number))
    end

    :ok
  end

  defp repositories(provider, connection, external_id) do
    Repo.all(
      from r in Repository,
        where:
          r.provider == ^provider.id() and r.external_id == ^external_id and
            r.connection_id == ^connection and r.status == "active"
    )
  end

  defp action(%{"action" => a}) when is_binary(a), do: "." <> a
  defp action(_), do: ""
end
