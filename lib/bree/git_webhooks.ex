defmodule Bree.GitWebhooks do
  @moduledoc """
  Verified webhook deliveries from git providers (ADR 0017). Each delivery is
  taken once: providers sign the body but not a timestamp, so a replayed
  delivery is recognized by its id and dropped. A push to a branch of a
  connected repository builds the environments it changed.
  """
  require Logger
  import Ecto.Query
  alias Bree.Repo
  alias Bree.Git.Repository

  @spec receive(module, Bree.GitProvider.delivery(), binary) ::
          :accepted | :duplicate | {:error, :malformed}
  def receive(provider, %{id: id, event: event}, body) do
    with {:ok, payload} when is_map(payload) <- Jason.decode(body) do
      {count, _} =
        Repo.system(fn ->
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
        end)

      meta = [provider: provider.id(), event: event, delivery: id]

      if count == 1 do
        Logger.info("webhook #{event}#{action(payload)} received", meta)
        dispatch(provider, event, payload)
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
  defp dispatch(provider, event, payload) do
    with {:ok, %{repository: external_id, branch: branch}} <-
           provider.pushed_branch(event, payload) do
      repos =
        Repo.system(fn ->
          Repo.all(
            from r in Repository,
              where: r.provider == ^provider.id() and r.external_id == ^external_id
          )
        end)

      for repo <- repos do
        Elixir.Task.Supervisor.start_child(Bree.Builds.Supervisor, fn ->
          Repo.put_org(repo.org_id)
          meta = [org_id: repo.org_id, repository: repo.path, branch: branch]

          case Bree.Builds.on_push(repo, branch) do
            {:ok, []} -> Logger.info("push: every environment is built already", meta)
            {:ok, ids} -> Logger.info("push: building #{length(ids)} environments", meta)
            {:error, e} -> Logger.warning("push: fetching failed: #{inspect(e)}", meta)
          end
        end)
      end
    end

    :ok
  end

  defp action(%{"action" => a}) when is_binary(a), do: "." <> a
  defp action(_), do: ""
end
