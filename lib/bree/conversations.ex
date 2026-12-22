defmodule Bree.Conversations do
  @moduledoc "Conversations and their front agents. Everything here is scoped to the caller's organization."

  import Ecto.Query
  alias Bree.{Agents, Audit, Profiles, Repo, Scope}
  alias Bree.Agents.Agent
  alias Bree.Conversations.Conversation

  @doc """
  Starts a conversation and its front agent, whose sandbox starts getting ready
  at once. `attrs` may hold a `:title` and what `Bree.Profiles.choose/2` reads.
  """
  def create(%Scope{org: org, principal: principal} = scope, attrs \\ %{}) do
    result =
      Repo.transact(fn ->
        with {:ok, version} <- Profiles.choose(scope, attrs) do
          conversation =
            Repo.insert!(%Conversation{
              org_id: org.id,
              created_by_id: principal.id,
              title: attrs[:title]
            })

          Agents.create_agent!(org, conversation.id, "front", profile: version)
          {:ok, conversation}
        end
      end)

    with {:ok, conversation} <- result do
      conversation = Repo.preload(conversation, :front_agent)

      Audit.record!(org.id, "conversation.created",
        principal_id: principal.id,
        subject: conversation
      )

      Agents.Server.kick(conversation.front_agent)
      {:ok, conversation}
    end
  end

  @doc "One side of a trial's case (ADR 0040): its front agent, not yet asked anything."
  def try_case(%Scope{org: org, principal: principal}, trial, version, title) do
    conversation =
      Repo.insert!(%Conversation{
        org_id: org.id,
        created_by_id: principal.id,
        title: title,
        trial_id: trial.id,
        trial_version_id: version.id
      })

    Agents.create_agent!(org, conversation.id, "front",
      profile: version,
      trial_tools: trial.tools
    )
  end

  @doc """
  The app's conversation about a resource for an audience, started if there is
  none (ADR 0039). Returns it with the front agent to start, or nil. A `trial`
  has its own for each version (ADR 0040). Run inside a transaction.
  """
  def for_app(%Scope{org: org, principal: principal}, app_id, resource, audience, version, trial) do
    key = [org_id: org.id, app_id: app_id, app_resource: resource, app_audience: audience]
    now = DateTime.utc_now()

    {key, existing} =
      if trial do
        key = key ++ [trial_id: trial.id, trial_version_id: version.id]
        {key, where(Conversation, ^key)}
      else
        {key, Conversation |> where(^key) |> where([c], is_nil(c.trial_id))}
      end

    {made, _} =
      Repo.insert_all(
        Conversation,
        [
          Map.merge(Map.new(key), %{
            id: UUIDv7.generate(),
            created_by_id: principal.id,
            inserted_at: now,
            updated_at: now
          })
        ],
        on_conflict: :nothing
      )

    conversation = Repo.one!(existing)

    front =
      if made == 1 do
        front =
          Agents.create_agent!(org, conversation.id, "front",
            app_id: app_id,
            profile: version,
            trial_tools: trial && trial.tools
          )

        Audit.record!(org.id, "conversation.created",
          principal_id: principal.id,
          subject: conversation
        )

        front
      end

    {conversation, front}
  end

  def get(%Scope{org: org}, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Conversation{app_id: nil, trial_id: nil} = c <-
           Repo.get_by(Conversation, id: id, org_id: org.id) do
      {:ok, Repo.preload(c, :front_agent)}
    else
      _ -> {:error, :not_found}
    end
  end

  def list(%Scope{org: org}) do
    Repo.all(
      from c in Conversation,
        where: c.org_id == ^org.id and is_nil(c.app_id) and is_nil(c.trial_id),
        order_by: [desc: c.inserted_at]
    )
  end

  @doc "An app's conversation, for the app: `get/2` and `list/1` leave these out."
  def of_app(org_id, id),
    do: Repo.get_by(Conversation, id: id, org_id: org_id) |> Repo.preload(:front_agent)

  @doc "A person's message to the conversation, for its front agent."
  def say(%Scope{principal: principal}, %Conversation{front_agent: %Agent{} = front}, body) do
    Agents.send_message(front, principal, body, "human")
  end
end
