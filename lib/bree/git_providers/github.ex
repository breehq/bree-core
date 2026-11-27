defmodule Bree.GitProviders.GitHub do
  @moduledoc "GitHub as a git provider (ADR 0017)."
  @behaviour Bree.GitProvider

  @impl true
  def id, do: "github"

  @impl true
  def commit_email(%{subject: id, login: login}), do: "#{id}+#{login}@users.noreply.github.com"
end
