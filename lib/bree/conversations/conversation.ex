defmodule Bree.Conversations.Conversation do
  @moduledoc """
  A thread on a surface, through the API, or in a connected app, where it's
  named by the app, its resource and its audience. It has one front agent.
  """
  use Bree.Schema

  schema "conversations" do
    field :org_id, :binary_id
    field :created_by_id, :binary_id
    field :title, :string
    field :app_id, :binary_id
    field :app_resource, :string
    field :app_audience, :string
    has_one :front_agent, Bree.Agents.Agent, where: [kind: "front"]
    field :trial_id, :binary_id
    field :trial_version_id, :binary_id
    timestamps()
  end
end
