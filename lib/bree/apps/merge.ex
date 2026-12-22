defmodule Bree.Apps.Merge do
  @moduledoc """
  Merges the user an app vouched for into another user (ADR 0039), moving
  every row that names either the user or its principals.
  """

  import Ecto.Query
  alias Bree.Repo
  alias Bree.Accounts.Principal
  alias Bree.Git.UserToken
  alias Bree.People.{Identity, InstanceAdmin, User, UserEmail}
  alias Bree.Auth.UserSession

  @user_columns [
    {"app_links", "user_id"},
    {"apps", "created_by_id"},
    {"audit_events", "user_id"},
    {"device_authorizations", "user_id"},
    {"git_apps", "created_by_id"},
    {"instance_admins", "user_id"},
    {"instance_secrets", "set_by_id"},
    {"setup_codes", "used_by_id"},
    {"slack_apps", "created_by_id"},
    {"user_emails", "user_id"},
    {"user_identities", "user_id"},
    {"user_provider_tokens", "user_id"},
    {"user_sessions", "user_id"}
  ]

  @principal_columns [
    {"app_accesses", "enabled_by_id"},
    {"app_access_tokens", "principal_id"},
    {"app_credentials", "principal_id"},
    {"approval_messages", "principal_id"},
    {"approvals", "decided_by_id"},
    {"approvals", "principal_id"},
    {"audit_events", "principal_id"},
    {"conversations", "created_by_id"},
    {"environment_builds", "principal_id"},
    {"environment_secret_approvals", "approved_by_id"},
    {"extension_hosts", "configured_by_id"},
    {"extension_hosts", "head_pushed_by_id"},
    {"extension_intents", "used_by_id"},
    {"extension_versions", "approved_by_id"},
    {"extension_versions", "merged_by_id"},
    {"extension_versions", "registered_by_id"},
    {"extensions", "principal_id"},
    {"git_connections", "created_by_id"},
    {"github_mentions", "principal_id"},
    {"invitations", "accepted_by_id"},
    {"invitations", "invited_by_id"},
    {"mcp_authorizations", "principal_id"},
    {"mcp_servers", "created_by_id"},
    {"messages", "principal_id"},
    {"network_rules", "created_by_id"},
    {"secrets", "set_by_id"},
    {"slack_connections", "installed_by_id"},
    {"slack_messages", "principal_id"},
    {"tasks", "requested_by_id"},
    {"tool_policy_rules", "created_by_id"}
  ]

  @one_each [{"app_credentials", "conversation_id"}, {"mcp_authorizations", "server_id"}]

  @doc "The columns a merge moves: every foreign key to users and principals."
  def columns, do: %{"users" => @user_columns, "principals" => @principal_columns}

  @doc "Whether only apps know this user, who has never signed in to Bree."
  def app_only?(user_id) do
    identities = Repo.all(from i in Identity, where: i.user_id == ^user_id, select: i.provider)

    identities != [] and Enum.all?(identities, &String.starts_with?(&1, "app:")) and
      Enum.all?([UserEmail, UserSession, InstanceAdmin, UserToken], fn schema ->
        not Repo.exists?(from r in schema, where: r.user_id == ^user_id)
      end)
  end

  @doc "Moves an app-only user into another and deletes it. Run inside a system transaction."
  def run(from, to) do
    cond do
      from == to -> {:error, :already_linked}
      not app_only?(from) -> {:error, :already_linked}
      shared_provider?(from, to) -> {:error, :other_account_linked}
      true -> move(from, to)
    end
  end

  defp shared_provider?(from, to) do
    providers = from i in Identity, where: i.user_id == ^from, select: i.provider

    Repo.exists?(
      from i in Identity, where: i.user_id == ^to and i.provider in subquery(providers)
    )
  end

  defp move(from, to) do
    for old <- Repo.all(from p in Principal, where: p.user_id == ^from) do
      case Repo.get_by(Principal, org_id: old.org_id, user_id: to) do
        nil -> old |> Ecto.Changeset.change(user_id: to) |> Repo.update!()
        kept -> fold(old, kept)
      end
    end

    Enum.each(@user_columns, &repoint(&1, from, to))
    Repo.delete_all(from u in User, where: u.id == ^from)
    :ok
  end

  defp fold(old, kept) do
    ids = [Ecto.UUID.dump!(old.id), Ecto.UUID.dump!(kept.id)]

    for {table, per} <- @one_each do
      Repo.query!(
        "DELETE FROM #{table} a USING #{table} b " <>
          "WHERE a.principal_id = $1 AND b.principal_id = $2 AND a.#{per} = b.#{per}",
        ids
      )
    end

    Enum.each(@principal_columns, &repoint(&1, old.id, kept.id))
    old |> Ecto.Changeset.change(user_id: nil) |> Repo.update!()
  end

  defp repoint({table, column}, from, to) do
    Repo.query!("UPDATE #{table} SET #{column} = $2 WHERE #{column} = $1", [
      Ecto.UUID.dump!(from),
      Ecto.UUID.dump!(to)
    ])
  end
end
