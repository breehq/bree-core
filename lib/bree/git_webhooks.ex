defmodule Bree.GitWebhooks do
  @moduledoc """
  Verified webhook deliveries from git providers (ADR 0017). Each delivery is
  taken once: providers sign the body but not a timestamp, so a replayed
  delivery is recognized by its id and dropped. A push to a branch of a
  connected repository builds the environments it changed.
  """
  require Logger
  import Ecto.Query
  alias Bree.{Jobs, Repo}
  alias Bree.Git.Repository
  alias Bree.Jobs.Push

  @spec receive(module, Bree.GitProvider.delivery(), binary) ::
          :accepted | :duplicate | {:error, :malformed}
  def receive(provider, %{id: id, event: event}, body) do
    with {:ok, payload} when is_map(payload) <- Jason.decode(body) do
      meta = [provider: provider.id(), event: event, delivery: id]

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

            if count == 1, do: enqueue(provider, id, event, payload)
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
    else
      _ -> {:error, :malformed}
    end
  end

  # A push builds what changed for the branch's tasks (ADR 0022).
  defp enqueue(provider, delivery_id, event, payload) do
    with {:ok, %{repository: external_id, branch: branch}} <-
           provider.pushed_branch(event, payload) do
      repos =
        Repo.all(
          from r in Repository,
            where: r.provider == ^provider.id() and r.external_id == ^external_id
        )

      for repo <- repos,
          do: Jobs.enqueue(Push.for(repo, provider.id(), delivery_id, branch))
    end

    :ok
  end

  defp action(%{"action" => a}) when is_binary(a), do: "." <> a
  defp action(_), do: ""
end
