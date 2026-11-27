defmodule Bree.Credentials do
  @moduledoc """
  Resolves a credential for an actor's outbound request, for bree-egress
  (ADR 0006, 0012). The URI names the organization; the actor must be a live
  agent of that organization, allowed that secret. Every answer is audited
  against the person the agent acts for.
  """
  require Logger
  alias Bree.{Agents, Audit, Repo, Secrets}
  alias Bree.Agents.Lookup

  @actor ~r|^spiffe://substrate-actor\.local/actor/([a-z0-9][a-z0-9-]*)/([a-z0-9][a-z0-9.-]*)$|
  @uri ~r|^ate-secret://bree\.bot/([0-9a-f-]{36})/([a-z0-9][a-z0-9._-]*)$|

  # Which secrets each kind of agent may resolve. Unknown means no.
  @allowed %{"front" => ~w(anthropic openai), "task" => ~w(anthropic openai)}

  @spec resolve(String.t(), String.t()) ::
          {:ok, binary} | {:error, :invalid | :forbidden | :not_found}
  def resolve(uri, actor_spiffe_id) when is_binary(uri) and is_binary(actor_spiffe_id) do
    with [_, atespace, actor] <- Regex.run(@actor, actor_spiffe_id) || {:error, :invalid},
         [_, org_id, name] <- Regex.run(@uri, uri) || {:error, :invalid} do
      case Lookup.by_actor(atespace, actor) do
        nil -> {:error, :forbidden}
        {agent, org} -> Repo.with_org(org.id, fn -> decide(agent, org, org_id, name) end)
      end
    end
  end

  def resolve(_, _), do: {:error, :invalid}

  defp decide(agent, org, org_id, name) do
    principal = Agents.acting_principal(agent.id)

    outcome =
      cond do
        org.id != org_id -> {:error, :forbidden}
        name not in Map.get(@allowed, agent.kind, []) -> {:error, :forbidden}
        true -> reveal(org.id, name)
      end

    Audit.record!(org.id, "credential.resolved",
      principal_id: principal && principal.id,
      agent_id: agent.id,
      outcome: if(match?({:ok, _}, outcome), do: "ok", else: "denied"),
      data: %{secret: name, requested_org: org_id, reason: elem_reason(outcome)}
    )

    outcome
  end

  defp reveal(org_id, name) do
    case Secrets.reveal(org_id, name) do
      {:ok, value, _} ->
        {:ok, value}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, :undecryptable} ->
        Logger.error("secret #{name} of organization #{org_id} doesn't decrypt")
        {:error, :not_found}
    end
  end

  defp elem_reason({:ok, _}), do: nil
  defp elem_reason({:error, reason}), do: reason
end
