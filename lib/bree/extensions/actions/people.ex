defmodule Bree.Extensions.Actions.People do
  @moduledoc """
  `people.lookup`: who someone is across Bree, GitHub and Slack, for an
  extension granted it. Only members of the organization are found.
  """

  import Ecto.Query
  alias Bree.Repo
  alias Bree.Accounts.Principal
  alias Bree.People.Identity

  def lookup(ctx, args) do
    if ctx.version.permissions["people"]["lookup"] do
      case find(ctx.org_id, args) do
        %Principal{} = p -> {:ok, %{"person" => view(ctx.org_id, p)}}
        nil -> {:error, "not_found", "no member matches"}
        {:error, m} -> {:error, "invalid", m}
      end
    else
      {:error, "denied", "the extension wasn't granted people.lookup"}
    end
  end

  @doc "The member `args` names by `handle`, `github_login` or `slack_user`."
  def find(org_id, %{"handle" => h}) when is_binary(h),
    do:
      Repo.one(
        from p in Principal,
          where:
            p.org_id == ^org_id and p.handle == ^h and p.kind == "human" and not is_nil(p.role)
      )

  def find(org_id, %{"github_login" => login}) when is_binary(login) do
    by_identity(org_id, fn ->
      from i in Identity,
        where: i.provider == "github" and fragment("lower(?)", i.login) == ^String.downcase(login)
    end)
  end

  def find(org_id, %{"slack_user" => user}) when is_binary(user) do
    by_identity(org_id, fn ->
      from i in Identity, where: like(i.provider, "slack:%") and i.subject == ^user
    end)
  end

  def find(_org_id, _), do: {:error, "lookup needs handle, github_login or slack_user"}

  defp by_identity(org_id, query) do
    user_ids = Repo.system(fn -> Repo.all(from i in query.(), select: i.user_id) end)

    Repo.one(
      from p in Principal,
        where:
          p.org_id == ^org_id and p.user_id in ^user_ids and p.kind == "human" and
            not is_nil(p.role),
        limit: 1
    )
  end

  @doc "A member as extensions see them."
  def view(org_id, %Principal{} = p) do
    identities =
      if p.user_id,
        do: Repo.system(fn -> Repo.all(from i in Identity, where: i.user_id == ^p.user_id) end),
        else: []

    teams =
      Bree.Slack.Connection
      |> where([c], c.org_id == ^org_id and c.status == "active")
      |> select([c], c.team_id)
      |> Repo.all()

    %{
      "handle" => p.handle,
      "name" => p.name,
      "member" => true,
      "role" => p.role,
      "github_login" => Enum.find_value(identities, &(&1.provider == "github" && &1.login)),
      "slack_user" =>
        Enum.find_value(identities, fn i ->
          Enum.any?(teams, &(i.provider == "slack:" <> &1)) && i.subject
        end)
    }
  end
end
