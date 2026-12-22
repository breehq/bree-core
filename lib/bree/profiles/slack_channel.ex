defmodule Bree.Profiles.SlackChannel do
  @moduledoc """
  The profile an owner set for a Slack channel; a nil `profile_id` is the
  built-in `bree`, whatever the organization's default.
  """
  use Bree.Schema

  schema "slack_channel_profiles" do
    field :org_id, :binary_id
    field :channel, :string
    field :profile_id, :binary_id
    timestamps()
  end
end
