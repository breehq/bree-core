defmodule Bree.Credentials do
  @moduledoc """
  Resolves a credential for a sandbox's outbound request, for bree-egress
  (ADR 0006, 0012, 0025). The URI names the organization; the sandbox must be a
  live agent of that organization, allowed that secret: a model credential, or
  a secret whose grant gives it to agents working where this one does, which an
  agent in a connected app's conversation never is (ADR 0039). Every
  answer is audited against the person the agent acts for.
  """
  require Logger
  alias Bree.{Agents, Audit, Repo, Secrets}
  alias Bree.Agents.Lookup

  @sandbox ~r|^spiffe://substrate-actor\.local/actor/([a-z0-9][a-z0-9-]*)/([a-z0-9][a-z0-9.-]*)$|
  @uri ~r|^ate-secret://bree\.bot/([0-9a-f-]{36})/([a-z0-9][a-z0-9._-]*)$|

  @kinds ~w(front task run)

  @spec resolve(String.t(), String.t()) ::
          {:ok, binary} | {:error, :invalid | :forbidden | :not_found}
  def resolve(uri, actor_spiffe_id) when is_binary(uri) and is_binary(actor_spiffe_id) do
    with [_, atespace, sandbox] <- Regex.run(@sandbox, actor_spiffe_id) || {:error, :invalid},
         [_, org_id, name] <- Regex.run(@uri, uri) || {:error, :invalid} do
      case Lookup.by_sandbox(atespace, sandbox) do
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
        not allowed?(agent, org.id, name) -> {:error, :forbidden}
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

  defp allowed?(%{kind: kind} = agent, org_id, name) when kind in @kinds do
    case Secrets.get(org_id, name) do
      nil ->
        false

      secret ->
        if Secrets.model?(secret),
          do: Bree.Models.harness(name) == agent.harness,
          else: granted?(agent, secret)
    end
  end

  defp allowed?(_agent, _org_id, _name), do: false

  defp granted?(%{app_id: nil} = agent, secret) do
    repo = Bree.Agents.Provisioner.repository(agent)
    Bree.Secrets.Grant.allows_agent?(secret.grant, repo && repo.path)
  end

  defp granted?(_app_agent, _secret), do: false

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
