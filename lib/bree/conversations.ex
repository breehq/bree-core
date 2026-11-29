defmodule Bree.Conversations do
  @moduledoc "Conversations and their front agents. Everything here is scoped to the caller's organization."

  import Ecto.Query
  alias Bree.{Agents, Audit, Repo, Scope}
  alias Bree.Agents.Agent
  alias Bree.Conversations.Conversation

  @doc "Starts a conversation and its front agent, whose sandbox starts getting ready at once."
  def create(%Scope{org: org, principal: principal}, attrs \\ %{}) do
    {:ok, conversation} =
      Repo.transact(fn ->
        conversation =
          Repo.insert!(%Conversation{
            org_id: org.id,
            created_by_id: principal.id,
            title: attrs[:title] || attrs["title"]
          })

        Agents.create_agent!(org, conversation.id, "front")
        {:ok, conversation}
      end)

    conversation = Repo.preload(conversation, :front_agent)

    Audit.record!(org.id, "conversation.created",
      principal_id: principal.id,
      subject: conversation
    )

    Agents.Server.kick(conversation.front_agent)
    {:ok, conversation}
  end

  def get(%Scope{org: org}, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Conversation{} = c <- Repo.get_by(Conversation, id: id, org_id: org.id) do
      {:ok, Repo.preload(c, :front_agent)}
    else
      _ -> {:error, :not_found}
    end
  end

  def list(%Scope{org: org}) do
    Repo.all(from c in Conversation, where: c.org_id == ^org.id, order_by: [desc: c.inserted_at])
  end

  @doc "A person's message to the conversation, for its front agent."
  def say(
        %Scope{principal: principal},
        %Conversation{front_agent: %Agent{} = front},
        body,
        opts \\ []
      ) do
    Agents.send_message(front, principal, body, "human",
      addressed: Keyword.get(opts, :addressed, true)
    )
  end
end
