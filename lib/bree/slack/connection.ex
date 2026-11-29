defmodule Bree.Slack.Connection do
  @moduledoc """
  A Slack workspace connected to an organization (ADR 0024): the app's
  installation there, with its bot token sealed by the install keyring.
  `status` is `active`, or `revoked` once Slack says the app was removed.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "slack_connections" do
    field :org_id, :binary_id
    field :team_id, :string
    field :team_name, :string
    field :app_id, :string
    field :bot_user_id, :string
    field :status, :string
    field :keyring, :string
    field :bot_token, :binary, redact: true
    field :bot_token_expires_at, :utc_datetime_usec
    field :refresh_token, :binary, redact: true
    field :installed_by_id, :binary_id
    timestamps()
  end
end
