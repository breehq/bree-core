defmodule Bree.Profiles.Trials do
  @moduledoc """
  Trying a version before it's active (ADR 0040). Each case is a fresh
  conversation on the version and another on the active one, acting as the
  owner, offering only the tools the trial names. Trial conversations are left
  out of conversation lists. Bree can't vouch for a person to an app, so an
  app's profile is tried through the app: the trial lets its assertions name
  either version for an hour.
  """
  import Ecto.Query
  alias Bree.{Agents, Audit, Conversations, Profiles, Repo, Scope}
  alias Bree.Apps.App
  alias Bree.Conversations.{Conversation, Message}
  alias Bree.Profiles.{Profile, Trial, Version}

  @lasts_seconds 3600
  @most_cases 20
  @most_tools 100
  @name_bytes 200
  @text_bytes 100_000

  @doc "Starts a trial and asks each case. Owners only."
  def start(%Scope{org: org} = scope, name, app_name, params) do
    with {:ok, app, profile} <- Profiles.manageable(scope, name, app_name),
         :ok <- owner(scope),
         {:ok, tools} <- tools(params["tools"]),
         {:ok, cases} <- cases(app, params["cases"]) do
      Repo.with_org(org.id, fn ->
        with {:ok, chosen} <- tried(profile, params["version"]),
             {:ok, {trial, started}} <- insert(scope, app, profile, chosen, tools, cases) do
          Enum.each(started, &ask(scope, &1))
          {:ok, view(trial)}
        end
      end)
    end
  end

  @doc "A trial with each case's answers so far. Owners only."
  def get(%Scope{org: org} = scope, name, app_name, id) do
    with {:ok, _app, profile} <- Profiles.manageable(scope, name, app_name),
         :ok <- owner(scope),
         {:ok, id} <- cast(id) do
      Repo.with_org(org.id, fn ->
        case Repo.get_by(Trial, id: id, org_id: org.id, profile_id: profile.id) do
          nil -> {:error, :no_trial}
          trial -> {:ok, view(trial)}
        end
      end)
    end
  end

  @doc """
  The trial that lets the app's assertion name version `number` of the profile
  `name` in the organization, with that version. Runs in system scope.
  """
  def allowing(org_id, %App{id: app_id}, name, number) do
    now = DateTime.utc_now()

    query =
      from t in Trial,
        join: p in Profile,
        on: p.id == t.profile_id,
        join: v in Version,
        on: v.profile_id == p.id and (v.id == t.version_id or v.id == t.active_version_id),
        where: t.org_id == ^org_id and p.app_id == ^app_id and p.name == ^name,
        where: v.number == ^number and is_nil(v.withdrawn_at) and t.expires_at > ^now,
        order_by: [desc: t.inserted_at],
        limit: 1,
        select: {t, v}

    case Repo.one(query) do
      nil -> {:error, :no_trial}
      {trial, version} -> {:ok, trial, version}
    end
  end

  defp owner(%Scope{principal: %{role: "owner", kind: "human"}}), do: :ok
  defp owner(_), do: {:error, :not_an_owner}

  defp cast(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :no_trial}
    end
  end

  defp tools(nil), do: {:ok, []}

  defp tools(tools) when is_list(tools) and length(tools) <= @most_tools do
    if Enum.all?(tools, &text?(&1, @name_bytes)),
      do: {:ok, tools},
      else: invalid("tools is a list of tool names or patterns")
  end

  defp tools(_), do: invalid("tools is a list of at most #{@most_tools} tool names or patterns")

  defp cases(%App{}, none) when none in [nil, []], do: {:ok, []}

  defp cases(%App{}, _),
    do: invalid("an app's profile is tried through the app: leave out cases")

  defp cases(nil, cases)
       when is_list(cases) and cases != [] and length(cases) <= @most_cases do
    names = Enum.map(cases, &(is_map(&1) && &1["name"]))

    cond do
      not Enum.all?(cases, &case?/1) ->
        invalid("each case has a name, a message and, if wanted, a context")

      names != Enum.uniq(names) ->
        invalid("each case needs its own name")

      true ->
        {:ok, Enum.map(cases, &Map.take(&1, ~w(name context message)))}
    end
  end

  defp cases(nil, _), do: invalid("cases is a list of 1 to #{@most_cases}")

  defp case?(%{"name" => name, "message" => message} = one),
    do:
      text?(name, @name_bytes) and text?(message, @text_bytes) and
        (one["context"] in [nil, ""] or text?(one["context"], @text_bytes))

  defp case?(_), do: false

  defp text?(value, limit),
    do:
      is_binary(value) and String.valid?(value) and byte_size(value) <= limit and
        String.trim(value) != ""

  defp invalid(message), do: {:error, {:invalid, message}}

  defp tried(profile, number) do
    profile = Repo.reload!(profile)

    case Profiles.version_of(profile, number) do
      nil -> {:error, :no_version}
      %{withdrawn_at: at} when at != nil -> invalid("version #{number} was withdrawn")
      %{id: id} when id == profile.active_version_id -> invalid("that version is the active one")
      version -> {:ok, {version, profile.active_version_id}}
    end
  end

  defp insert(%Scope{org: org, principal: principal} = scope, app, profile, chosen, tools, cases) do
    {version, active_id} = chosen
    active = active_id && Repo.get!(Version, active_id)

    Repo.transact(fn ->
      trial =
        Repo.insert!(%Trial{
          org_id: org.id,
          profile_id: profile.id,
          version_id: version.id,
          active_version_id: active_id,
          tools: tools,
          cases: cases,
          created_by_id: principal.id,
          expires_at: DateTime.add(DateTime.utc_now(), @lasts_seconds)
        })

      started =
        for one <- cases, side <- Enum.reject([version, active], &is_nil/1) do
          {Conversations.try_case(scope, trial, side, one["name"]), one}
        end

      Audit.record!(org.id, "profile.trial_started",
        principal_id: principal.id,
        subject: profile,
        data: %{
          name: profile.name,
          app: app && app.name,
          version: version.number,
          cases: length(cases),
          tools: tools
        }
      )

      {:ok, {trial, started}}
    end)
  end

  defp ask(%Scope{principal: principal}, {front, one}) do
    {:ok, _} =
      Agents.send_message(front, principal, one["message"], "human", context: one["context"])
  end

  defp view(%Trial{} = trial) do
    ids = [trial.version_id | List.wrap(trial.active_version_id)]

    numbers =
      Map.new(Repo.all(from v in Version, where: v.id in ^ids, select: {v.id, v.number}))

    conversations =
      from(c in Conversation, where: c.trial_id == ^trial.id, preload: :front_agent)
      |> Repo.all()
      |> Map.new(&{{&1.title, &1.trial_version_id}, &1})

    cases =
      for one <- trial.cases do
        %{
          name: one["name"],
          context: one["context"],
          message: one["message"],
          version: side(conversations[{one["name"], trial.version_id}]),
          active: side(conversations[{one["name"], trial.active_version_id}])
        }
      end

    %{
      id: trial.id,
      version: numbers[trial.version_id],
      active_version: numbers[trial.active_version_id],
      tools: trial.tools,
      expires_at: trial.expires_at,
      cases: cases
    }
  end

  defp side(nil), do: nil

  defp side(%Conversation{id: id, front_agent: front}) do
    message = Repo.get_by(Message, agent_id: front.id)
    run = Agents.latest_run(front.id)

    {status, answer} =
      cond do
        message && message.status == "failed" -> {"failed", message.error}
        run == nil -> {"waiting", nil}
        run.status == "running" -> {"running", nil}
        true -> {run.status, Agents.run_text(run.id)}
      end

    %{conversation_id: id, status: status, answer: answer}
  end
end
