defmodule Bree.Conversations.Conversation do
  @moduledoc "A thread on a surface, or through the API. It has one front agent."
  use Bree.Schema

  schema "conversations" do
    field :org_id, :binary_id
    field :created_by_id, :binary_id
    field :title, :string
    has_one :front_agent, Bree.Agents.Agent, where: [kind: "front"]
    timestamps()
  end
end
