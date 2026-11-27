defmodule Bree.GitWebhooks do
  @moduledoc """
  Verified webhook deliveries from git providers (ADR 0017). Each delivery is
  taken once: providers sign the body but not a timestamp, so a replayed
  delivery is recognized by its id and dropped.
  """
  require Logger
  alias Bree.Repo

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
        :accepted
      else
        Logger.warning("webhook #{id} was already received; dropped", meta)
        :duplicate
      end
    else
      _ -> {:error, :malformed}
    end
  end

  defp action(%{"action" => a}) when is_binary(a), do: "." <> a
  defp action(_), do: ""
end
