defmodule Bree.Extensions.Actions.AsPerson do
  @moduledoc """
  Acting for the person who clicked an extension's button (ADR 0030). Only
  while handling that click, only the exact action and arguments the button's
  intent declared when it was posted, only once, and only what both the
  extension and the person may do.
  """

  import Ecto.Query
  alias Bree.{Git, Repo}
  alias Bree.Accounts.Principal
  alias Bree.Extensions.{Delivery, Intent}

  def authorize(ctx, action, args) do
    with :ok <- check(args["as"] == "person", "invalid", ~s(as is "person")),
         %Delivery{kind: "interaction", payload: %{"principal_id" => pid, "event" => event}}
         when is_binary(pid) <-
           ctx.delivery ||
             {:error, "denied", "acting for a person needs the click that authorized it"},
         intent_id when is_binary(intent_id) <-
           args["intent"] || {:error, "invalid", "intent is required"},
         :ok <-
           check(
             get_in(event, ["payload", "intent", "id"]) == intent_id,
             "denied",
             "this click didn't carry that intent"
           ),
         %Intent{} = intent <-
           Repo.get(Intent, intent_id) || {:error, "not_found", "no intent #{intent_id}"},
         :ok <-
           check(
             intent.extension_id == ctx.extension.id and
               intent.workflow_instance_id == ctx.instance.id,
             "denied",
             "the intent isn't this workflow instance's"
           ),
         :ok <-
           check(
             intent.action == action,
             "denied",
             "the intent authorizes #{intent.action}, not #{action}"
           ),
         :ok <-
           check(
             intent.arguments == Map.drop(args, ["as", "intent"]),
             "denied",
             "the arguments differ from the intent's"
           ),
         %Principal{kind: "human", role: role} = person when role != nil <-
           Repo.get(Principal, pid) || {:error, "denied", "the person isn't a member"},
         :ok <- check(intent.used_at == nil, "conflict", "that button was already used"),
         :ok <- may(person, action, intent.arguments, ctx) do
      {:ok, person, intent}
    else
      {:error, _, _} = e -> e
      %Principal{} -> {:error, "denied", "only a person can authorize this"}
      _ -> {:error, "denied", "acting for a person needs the click that authorized it"}
    end
  end

  # The person must be able to do it themselves.
  defp may(person, "github.request", %{"path" => path}, _ctx) when is_binary(path) do
    with [_, owner, name] <-
           Regex.run(~r{^/repos/([^/]+)/([^/?]+)}, path) ||
             {:error, "invalid", "path is a repository path"},
         {:ok, repo} <- Git.get_repository(person.org_id, owner <> "/" <> name) |> repo(),
         :ok <- writable(repo, person) do
      :ok
    end
  end

  # A task started for a person pushes as them: they must be able to push.
  defp may(person, "tasks.start", %{"repository" => path}, _ctx) when is_binary(path) do
    with {:ok, repo} <- Git.get_repository(person.org_id, path) |> repo(),
         do: writable(repo, person)
  end

  defp may(_person, "http.request", _args, _ctx), do: :ok

  defp may(_person, action, _args, _ctx),
    do: {:error, "denied", "#{action} can't be done for a person"}

  defp repo({:ok, repo}), do: {:ok, repo}
  defp repo(_), do: {:error, "not_found", "that repository isn't connected"}

  defp writable(repo, person) do
    provider = Bree.GitProvider.get(repo.provider)

    with {:ok, {:user, token}} <- Git.acting_as(person, provider),
         {:ok, %{"permissions" => %{"push" => true}}} <-
           Bree.GitProviders.GitHub.App.user_get(token, "/repositories/#{repo.external_id}") do
      :ok
    else
      {:error, m} when is_binary(m) -> {:error, "denied", m}
      _ -> {:error, "denied", "#{person.name} can't write to #{repo.path}"}
    end
  end

  @doc "Marks the intent used, in the caller's transaction; once only."
  def use_once(intent, person, ctx) do
    {n, _} =
      Repo.update_all(
        from(i in Intent, where: i.id == ^intent.id and is_nil(i.used_at)),
        set: [used_at: DateTime.utc_now(), used_by_id: person.id, delivery_id: ctx.delivery_id]
      )

    if n == 1 do
      Bree.Audit.record!(ctx.org_id, "extension.intent_used",
        principal_id: person.id,
        subject: intent,
        data: %{extension: ctx.extension.name, action: intent.action, arguments: intent.arguments}
      )

      :ok
    else
      {:error, "conflict", "that button was already used"}
    end
  end

  defp check(true, _, _), do: :ok
  defp check(_, code, m), do: {:error, code, m}
end
