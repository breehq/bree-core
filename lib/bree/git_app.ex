defmodule Bree.GitApp do
  @moduledoc "The install's app at a git provider's host (ADR 0017). Its secrets are instance secrets."
  use Bree.Schema

  schema "git_apps" do
    field :provider, :string
    field :host, :string
    field :app_id, :string
    field :slug, :string
    field :name, :string
    field :client_id, :string
    field :owner, :string
    field :owner_type, :string
    field :html_url, :string
    field :created_by_id, :binary_id
    timestamps()
  end
end
