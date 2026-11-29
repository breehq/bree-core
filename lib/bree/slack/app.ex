defmodule Bree.Slack.App do
  @moduledoc "The install's Slack app (ADR 0024). Its client and signing secrets are instance secrets."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "slack_apps" do
    field :app_id, :string
    field :client_id, :string
    field :name, :string
    field :created_by_id, :binary_id
    timestamps()
  end
end
