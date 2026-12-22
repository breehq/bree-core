defmodule Bree.Profiles do
  @moduledoc """
  Agent profiles (ADR 0040): what a front agent is for. A profile guides the
  agent and grants it nothing. Publishing makes a version that never changes,
  an owner activates one, and code chooses the profile of a new conversation.
  The built-in `bree` has no rows: a nil version is it.
  """

  import Ecto.Query
  require Logger

  alias Bree.{Apps, Audit, Repo, Scope}
  alias Bree.Agents.{Agent, Instructions, Run}
  alias Bree.Apps.App
  alias Bree.Profiles.{Addition, Profile, Settings, SlackChannel, Version}
  alias Bree.Tools.Policy
  alias Bree.Tools.Policy.Rule

  @builtin "bree"
  @reserved [@builtin, "default"]
  @instructions_tokens 900
  @prompt_tokens 1_500
  @addition_tokens 200
  @max_procedures 50
  @max_body 20_000
  @model ~r/^[A-Za-z0-9._:\/-]{1,100}$/
  @channel ~r/^[CDG][A-Z0-9]{1,30}$/

  @doc "The version an agent runs on, or nil for the built-in `bree`."
  def of(%Agent{profile_version_id: nil}), do: nil

  def of(%Agent{org_id: org_id, profile_version_id: id}),
    do: Repo.with_org(org_id, fn -> Repo.get!(Version, id) end)

  @doc "Whether an agent on this version hands work to tasks, as `bree` does."
  def delegates?(nil), do: true
  def delegates?(%Version{delegates: delegates}), do: delegates

  @doc """
  The profile and version behind each of `version_ids`, as runs record them.
  Nil is the built-in `bree`, which has no version numbers.
  """
  def labels(version_ids) do
    ids = version_ids |> Enum.reject(&is_nil/1) |> Enum.uniq()

    found =
      if ids == [],
        do: [],
        else:
          Repo.all(
            from v in Version,
              join: p in Profile,
              on: p.id == v.profile_id,
              where: v.id in ^ids,
              select:
                {v.id,
                 %{profile: p.name, version: v.number, withdrawn: not is_nil(v.withdrawn_at)}}
          )

    Map.new([{nil, %{profile: @builtin, version: nil, withdrawn: false}} | found])
  end

  @doc "Which of `run_ids` ran on a version that has since been withdrawn."
  def withdrawn_runs(run_ids) do
    case run_ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        MapSet.new()

      ids ->
        Repo.all(
          from r in Run,
            join: v in Version,
            on: v.id == r.profile_version_id,
            where: r.id in ^ids and not is_nil(v.withdrawn_at),
            select: r.id
        )
        |> MapSet.new()
    end
  end

  @doc """
  The version a front agent's conversation is due to move to before its next
  message, or nil: the one asked for when a version was activated, or the
  active one once its own is withdrawn, `:none` when no version is active then.
  Runs in the agent's organization.
  """
  def moves_to(%Agent{profile_version_id: nil}), do: nil

  def moves_to(%Agent{profile_version_id: id, pending_move: move}) do
    current = Repo.get!(Version, id)
    asked = move["profile_version_id"]
    asked = asked && asked != id && Repo.get(Version, asked)

    cond do
      match?(%Version{withdrawn_at: nil}, asked) -> asked
      current.withdrawn_at -> active_of(current.profile_id) || :none
      true -> nil
    end
  end

  defp active_of(profile_id) do
    Repo.one(
      from p in Profile,
        join: v in Version,
        on: v.id == p.active_version_id,
        where: p.id == ^profile_id,
        select: v
    )
  end

  @doc "A version's procedures, as catalog entries."
  def procedure_entries(nil), do: []

  def procedure_entries(%Version{procedures: procedures}) do
    for %{"name" => name, "when" => use_when, "body" => body} <- procedures do
      %Bree.Catalog.Entry{
        id: name,
        type: :procedure,
        section: :procedures,
        title: String.replace(name, "-", " "),
        what: use_when,
        steps: body,
        agents: [:front],
        keywords: String.split(name, ["-", "_", "."], trim: true)
      }
    end
  end

  @doc "Whether a version's tools, if it narrows them, include `name`."
  def names?(nil, _name), do: true
  def names?(%{tools: nil}, _name), do: true
  def names?(%{tools: patterns}, name), do: Enum.any?(patterns, &Rule.names?(&1, name))

  @doc "The organization's profiles and those of the apps it can see, by name."
  def list(%Scope{org: org} = scope) do
    apps = Map.new(Apps.list(scope), &{&1.id, &1.name})
    ids = Map.keys(apps)

    Repo.with_org(org.id, fn ->
      Repo.all(
        from p in Profile,
          where: (p.org_id == ^org.id and is_nil(p.app_id)) or p.app_id in ^ids,
          order_by: [p.name, p.id]
      )
      |> Enum.map(&summary(&1, apps[&1.app_id]))
    end)
  end

  @doc "A profile with its versions, newest first, and the organization's addition."
  def show(%Scope{org: org} = scope, name, app_name \\ nil) do
    with {:ok, app} <- app(scope, app_name),
         {:ok, profile} <- fetch(org.id, app, name) do
      Repo.with_org(org.id, fn ->
        versions =
          Repo.all(
            from v in Version, where: v.profile_id == ^profile.id, order_by: [desc: v.number]
          )

        {:ok,
         profile
         |> summary(app && app.name)
         |> Map.merge(%{
           versions: Enum.map(versions, &version_view/1),
           addition: addition(org.id, profile.id)
         })}
      end)
    end
  end

  @doc """
  Publishes the whole profile as its next version, creating the profile on the
  first. Refused when it's over its limits.
  """
  def publish(%Scope{org: org} = scope, name, app_name, attrs) do
    with {:ok, app} <- app(scope, app_name),
         :ok <- may_change(scope, app),
         :ok <- name(name),
         {:ok, fields} <- fields(attrs),
         :ok <- within_limits(org.id, app, fields) do
      owner_org = owner_org(org, app)

      in_scope(owner_org, fn ->
        Repo.transact(fn ->
          Repo.insert_all(
            Profile,
            [new_row(%{org_id: owner_org, app_id: app && app.id, name: name})],
            on_conflict: :nothing
          )

          profile = Repo.one!(from p in named(owner_org, app, name), lock: "FOR UPDATE")
          number = profile.latest_version + 1

          version =
            Repo.insert!(
              struct(
                Version,
                Map.merge(fields, %{org_id: owner_org, profile_id: profile.id, number: number})
              )
            )

          profile |> Ecto.Changeset.change(latest_version: number) |> Repo.update!()
          changed(scope, owner_org, "profile.version_published", profile, app, %{version: number})
          {:ok, version}
        end)
      end)
    end
  end

  @doc """
  Makes a version the one new conversations get. With `move_open: true` the
  conversations open on another version move to it, each at its next message;
  without it, a move asked for before is dropped.
  """
  def activate(%Scope{org: org} = scope, name, app_name, number, opts \\ []) do
    with {:ok, app} <- app(scope, app_name),
         :ok <- may_change(scope, app),
         {:ok, profile} <- fetch(org.id, app, name) do
      in_scope(profile.org_id, fn ->
        Repo.transact(fn ->
          profile = locked(profile)

          case version_of(profile, number) do
            nil ->
              {:error, :no_version}

            %Version{withdrawn_at: nil} = version ->
              make_active(scope, profile, app, version, opts[:move_open] == true)

            version ->
              withdrawn(version)
          end
        end)
      end)
    end
  end

  @doc "The profile a caller may change, with its app when it is an app's."
  def manageable(%Scope{org: org} = scope, name, app_name) do
    with {:ok, app} <- app(scope, app_name),
         :ok <- may_change(scope, app),
         {:ok, profile} <- fetch(org.id, app, name) do
      {:ok, app, profile}
    end
  end

  @doc """
  Withdraws a version that does harm. Conversations on it move to the active
  version at their next message, and it can't be activated again. The active
  one is withdrawn only with `activate:` naming the version to take its place.
  """
  def withdraw(%Scope{org: org} = scope, name, app_name, number, opts \\ []) do
    with {:ok, app} <- app(scope, app_name),
         :ok <- may_change(scope, app),
         {:ok, profile} <- fetch(org.id, app, name) do
      in_scope(profile.org_id, fn ->
        Repo.transact(fn ->
          profile = locked(profile)

          case version_of(profile, number) do
            nil ->
              {:error, :no_version}

            %Version{withdrawn_at: nil} = version ->
              with :ok <- replace(scope, profile, app, version, opts[:activate]) do
                version =
                  version
                  |> Ecto.Changeset.change(withdrawn_at: DateTime.utc_now())
                  |> Repo.update!()

                Bree.Profiles.Approvals.settled(version, "declined", scope.principal)

                changed(scope, profile.org_id, "profile.version_withdrawn", profile, app, %{
                  version: version.number
                })

                {:ok, version}
              end

            version ->
              {:ok, version}
          end
        end)
      end)
    end
  end

  defp replace(scope, profile, app, version, number) do
    case number && version_of(profile, number) do
      nil when number != nil ->
        {:error, :no_version}

      nil when profile.active_version_id == version.id ->
        {:error,
         {:invalid,
          "version #{version.number} is the active one: name another version to activate"}}

      nil ->
        :ok

      %Version{id: id} when id == version.id ->
        {:error, {:invalid, "name another version than the one being withdrawn"}}

      %Version{withdrawn_at: nil} = other ->
        {:ok, _} = make_active(scope, profile, app, other, false)
        :ok

      other ->
        withdrawn(other)
    end
  end

  defp locked(%Profile{id: id}),
    do: Repo.one!(from p in Profile, where: p.id == ^id, lock: "FOR UPDATE")

  defp withdrawn(%Version{number: number}),
    do: {:error, {:invalid, "version #{number} was withdrawn"}}

  defp make_active(scope, profile, app, version, move_open?) do
    profile |> Ecto.Changeset.change(active_version_id: version.id) |> Repo.update!()
    move(profile, version, move_open?)
    Bree.Profiles.Approvals.settled(version, "approved", scope.principal)

    changed(scope, profile.org_id, "profile.activated", profile, app, %{
      version: version.number,
      move_open: move_open?
    })

    {:ok, version}
  end

  defp move(profile, version, move_open?) do
    fronts =
      from a in Agent,
        where:
          a.kind == "front" and is_nil(a.trial_tools) and
            a.profile_version_id in subquery(
              from v in Version, where: v.profile_id == ^profile.id, select: v.id
            )

    Repo.update_all(where(fronts, [a], not is_nil(a.pending_move)), set: [pending_move: nil])

    if move_open? do
      Repo.update_all(where(fronts, [a], a.profile_version_id != ^version.id),
        set: [pending_move: %{"profile_version_id" => version.id}]
      )
    end
  end

  @doc ~S(Sets what the organization adds to an app's profile; "" clears it. Owners only.)
  def put_addition(%Scope{principal: %{role: "owner"}} = scope, name, app_name, text)
      when is_binary(text) and is_binary(app_name) do
    %{org: org} = scope
    text = String.trim(text)

    with {:ok, app} <- app(scope, app_name),
         {:ok, profile} <- fetch(org.id, app, name),
         :ok <- within(text, @addition_tokens, "the addition") do
      Repo.with_org(org.id, fn ->
        Repo.transact(fn ->
          store_addition(org.id, profile.id, text)

          changed(scope, org.id, "profile.addition_set", profile, app, %{
            bytes: byte_size(text)
          })

          {:ok, addition(org.id, profile.id)}
        end)
      end)
    end
  end

  def put_addition(%Scope{principal: %{role: "owner"}}, _name, _app, _text),
    do: {:error, {:invalid, "an addition is text, to an app's profile: name the app"}}

  def put_addition(_scope, _name, _app, _text), do: {:error, :not_an_owner}

  defp store_addition(org_id, profile_id, "") do
    Repo.delete_all(
      from a in Addition, where: a.org_id == ^org_id and a.profile_id == ^profile_id
    )
  end

  defp store_addition(org_id, profile_id, text) do
    Repo.insert!(%Addition{org_id: org_id, profile_id: profile_id, text: text},
      on_conflict: {:replace, [:text, :updated_at]},
      conflict_target: [:org_id, :profile_id]
    )
  end

  @doc "The organization's addition to a profile, or nil."
  def addition(org_id, profile_id) do
    Repo.one(
      from a in Addition,
        where: a.org_id == ^org_id and a.profile_id == ^profile_id,
        select: a.text
    )
  end

  @doc "The name of the organization's default profile."
  def default(%Scope{org: org}) do
    Repo.with_org(org.id, fn -> default_name(org.id) end)
  end

  defp default_name(org_id) do
    Repo.one(
      from s in Settings,
        join: p in Profile,
        on: p.id == s.default_profile_id,
        where: s.org_id == ^org_id,
        select: p.name
    ) || @builtin
  end

  @doc "Sets the organization's default profile. Owners only."
  def put_default(%Scope{org: org, principal: %{role: "owner"}} = scope, name) do
    Repo.with_org(org.id, fn ->
      with {:ok, profile} <- chosen(org.id, name) do
        Repo.insert!(%Settings{org_id: org.id, default_profile_id: profile && profile.id},
          on_conflict: {:replace, [:default_profile_id, :updated_at]},
          conflict_target: :org_id
        )

        changed(scope, org.id, "profile.default_set", profile, nil, %{profile: name})
        {:ok, name}
      end
    end)
  end

  def put_default(_scope, _name), do: {:error, :not_an_owner}

  @doc "Sets a Slack channel's profile; nil clears it. Owners only."
  def put_channel(%Scope{org: org, principal: %{role: "owner"}} = scope, channel, name) do
    if is_binary(channel) and channel =~ @channel do
      Repo.with_org(org.id, fn -> set_channel(scope, channel, name) end)
    else
      {:error, {:invalid, "a Slack channel's id, such as C0123ABC (bree slack channels)"}}
    end
  end

  def put_channel(_scope, _channel, _name), do: {:error, :not_an_owner}

  @doc """
  The version a new conversation gets, nil for `bree`: the Slack `channel`'s
  setting, else the `profile` asked for, else the organization's default.
  A `version` other than the active one is an owner's trial. Runs in the
  caller's database scope.
  """
  def choose(%Scope{org: org, principal: principal}, attrs) do
    set =
      attrs[:channel] &&
        Repo.get_by(SlackChannel, org_id: org.id, channel: attrs[:channel])

    case {set, attrs[:profile], attrs[:version]} do
      {%SlackChannel{profile_id: nil}, _, _} ->
        {:ok, nil}

      {%SlackChannel{profile_id: id}, _, _} ->
        active(Repo.get!(Profile, id))

      {nil, nil, nil} ->
        {:ok, default_version(org.id)}

      {nil, nil, _version} ->
        {:error, {:invalid, "name the profile the version is of"}}

      {nil, @builtin, nil} ->
        {:ok, nil}

      {nil, name, number} ->
        asked(org.id, principal, name, number)
    end
  end

  @doc """
  The version an app's new conversation gets: the profile its assertion names,
  else the organization's default. Runs in system scope.
  """
  def choose_for_app(org_id, %App{}, nil), do: {:ok, default_version(org_id)}

  def choose_for_app(org_id, %App{} = app, name) do
    case Repo.one(named(org_id, app, name)) do
      %Profile{} = profile -> active(profile)
      nil -> {:error, :not_found}
    end
  end

  defp asked(org_id, principal, name, number) do
    case is_binary(name) && Repo.one(named(org_id, nil, name)) do
      %Profile{} = profile when number == nil ->
        active(profile)

      %Profile{} = profile ->
        trial(profile, principal, number)

      _ ->
        {:error, :not_found}
    end
  end

  defp trial(profile, principal, number) do
    case version_of(profile, number) do
      nil -> {:error, :no_version}
      %{withdrawn_at: at} = version when at != nil -> withdrawn(version)
      %{id: id} = version when id == profile.active_version_id -> {:ok, version}
      version when principal.role == "owner" -> {:ok, version}
      _ -> {:error, :not_an_owner}
    end
  end

  defp active(%Profile{active_version_id: nil, name: name}),
    do: {:error, {:invalid, "#{name} has no active version"}}

  defp active(%Profile{active_version_id: id}), do: {:ok, Repo.get!(Version, id)}

  defp default_version(org_id) do
    Repo.one(
      from s in Settings,
        join: p in Profile,
        on: p.id == s.default_profile_id,
        join: v in Version,
        on: v.id == p.active_version_id,
        where: s.org_id == ^org_id,
        select: v
    )
  end

  defp set_channel(%Scope{org: org} = scope, channel, nil) do
    Repo.delete_all(from c in SlackChannel, where: c.org_id == ^org.id and c.channel == ^channel)

    changed(scope, org.id, "profile.channel_set", nil, nil, %{channel: channel, profile: nil})
    {:ok, nil}
  end

  defp set_channel(%Scope{org: org} = scope, channel, name) do
    with {:ok, profile} <- chosen(org.id, name) do
      Repo.insert!(
        %SlackChannel{org_id: org.id, channel: channel, profile_id: profile && profile.id},
        on_conflict: {:replace, [:profile_id, :updated_at]},
        conflict_target: [:org_id, :channel]
      )

      changed(scope, org.id, "profile.channel_set", profile, nil, %{
        channel: channel,
        profile: name
      })

      {:ok, name}
    end
  end

  defp chosen(_org_id, @builtin), do: {:ok, nil}

  defp chosen(org_id, name) do
    case is_binary(name) && Repo.one(named(org_id, nil, name)) do
      %Profile{active_version_id: nil} ->
        {:error, {:invalid, "#{name} has no active version"}}

      %Profile{} = profile ->
        {:ok, profile}

      _ ->
        {:error, :not_found}
    end
  end

  defp app(_scope, nil), do: {:ok, nil}
  defp app(scope, name), do: Apps.fetch(scope, name)

  defp may_change(%Scope{principal: principal}, %App{} = app),
    do: Apps.authorize_change(principal, app)

  defp may_change(%Scope{principal: %{role: "owner"}}, nil), do: :ok
  defp may_change(_scope, nil), do: {:error, :not_an_owner}

  defp owner_org(org, nil), do: org.id
  defp owner_org(_org, %App{org_id: org_id}), do: org_id

  defp in_scope(nil, fun), do: Repo.system(fun)
  defp in_scope(org_id, fun), do: Repo.with_org(org_id, fun)

  defp named(org_id, nil, name),
    do: from(p in Profile, where: p.org_id == ^org_id and is_nil(p.app_id) and p.name == ^name)

  defp named(_org_id, %App{id: id}, name),
    do: from(p in Profile, where: p.app_id == ^id and p.name == ^name)

  defp fetch(org_id, app, name) do
    case is_binary(name) && Repo.with_org(org_id, fn -> Repo.one(named(org_id, app, name)) end) do
      %Profile{} = profile -> {:ok, profile}
      _ -> {:error, :not_found}
    end
  end

  @doc "The profile's version by that number, as asked for, or nil. Runs in the caller's scope."
  def version_of(%Profile{id: id}, number) do
    case Integer.parse(to_string(number)) do
      {n, ""} when n > 0 and n < 1_000_000_000 ->
        Repo.get_by(Version, profile_id: id, number: n)

      _ ->
        nil
    end
  end

  defp new_row(attrs) do
    now = DateTime.utc_now()

    Map.merge(attrs, %{
      id: UUIDv7.generate(),
      latest_version: 0,
      inserted_at: now,
      updated_at: now
    })
  end

  defp name(name) do
    cond do
      name in @reserved -> {:error, {:invalid, "#{name} is reserved"}}
      Apps.profile_name?(name) -> :ok
      true -> {:error, {:invalid, "a profile's name is lowercase letters, digits, . _ and -"}}
    end
  end

  defp fields(attrs) do
    with {:ok, display_name} <- line(attrs["display_name"], "display_name", 80),
         {:ok, instructions} <- text(attrs["instructions"], "instructions", @max_body),
         {:ok, procedures} <- procedures(attrs["procedures"] || []),
         {:ok, tools} <- tools(attrs["tools"]),
         {:ok, model} <- model(attrs["model"]),
         {:ok, delegates} <- delegates(Map.get(attrs, "delegates", false)),
         :ok <- harness(attrs["harness"]) do
      {:ok,
       %{
         display_name: display_name,
         instructions: instructions,
         procedures: procedures,
         tools: tools,
         model: model,
         delegates: delegates
       }}
    end
  end

  defp text(value, field, max) do
    if is_binary(value) and String.valid?(value) and String.trim(value) != "" and
         byte_size(value) <= max and not String.contains?(value, <<0>>),
       do: {:ok, String.trim(value)},
       else: {:error, {:invalid, "#{field} is text, at most #{max} bytes"}}
  end

  defp line(value, field, max) do
    with {:ok, line} <- text(value, field, max) do
      if line =~ ~r/[\x00-\x1f\x7f]|\x{2028}|\x{2029}/u,
        do: {:error, {:invalid, "#{field} is one line"}},
        else: {:ok, line}
    end
  end

  defp procedures(list) when is_list(list) and length(list) <= @max_procedures do
    with {:ok, procedures} <- collect(list, &procedure/1) do
      names = Enum.map(procedures, & &1["name"])

      if names == Enum.uniq(names),
        do: {:ok, procedures},
        else: {:error, {:invalid, "two procedures have the same name"}}
    end
  end

  defp procedures(_),
    do: {:error, {:invalid, "procedures is a list of at most #{@max_procedures}"}}

  defp procedure(%{"name" => name, "when" => use_when, "body" => body}) do
    with :ok <- name(name),
         {:ok, use_when} <- line(use_when, "a procedure's when", 500),
         {:ok, body} <- text(body, "a procedure's body", @max_body) do
      {:ok, %{"name" => name, "when" => use_when, "body" => body}}
    end
  end

  defp procedure(_), do: {:error, {:invalid, "a procedure has a name, when and body"}}

  defp collect(list, fun) do
    Enum.reduce_while(Enum.reverse(list), {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  defp tools(nil), do: {:ok, nil}

  defp tools(list) do
    if is_list(list) and length(list) <= 200 and Enum.all?(list, &Policy.pattern?/1),
      do: {:ok, Enum.uniq(list)},
      else: {:error, {:invalid, "tools is null or a list of tool names, <server>__* or *"}}
  end

  defp model(nil), do: {:ok, nil}

  defp model(model) do
    if is_binary(model) and model =~ @model,
      do: {:ok, model},
      else: {:error, {:invalid, "model is a model's name"}}
  end

  defp delegates(value) when is_boolean(value), do: {:ok, value}
  defp delegates(_), do: {:error, {:invalid, "delegates is true or false"}}

  defp harness(harness) when harness in [nil, "claude-code"], do: :ok

  defp harness(_),
    do: {:error, {:invalid, "front agents with a profile run only on claude-code"}}

  defp within_limits(org_id, app, fields) do
    largest =
      Instructions.largest_profile_prompt(
        if(app, do: nil, else: org_id),
        fields,
        String.duplicate("x", @addition_tokens * 4)
      )

    with :ok <- within(fields.instructions, @instructions_tokens, "instructions") do
      within(largest, @prompt_tokens, "the whole prompt at its largest")
    end
  end

  defp within(text, limit, what) do
    tokens = div(byte_size(text) + 3, 4)

    if tokens <= limit,
      do: :ok,
      else:
        {:error,
         {:invalid,
          "#{what} is #{tokens - limit} tokens too long: #{tokens} estimated, at most #{limit}"}}
  end

  defp summary(%Profile{} = p, app_name) do
    active = p.active_version_id && Repo.get(Version, p.active_version_id)

    %{
      name: p.name,
      app: app_name,
      display_name: active && active.display_name,
      active_version: active && active.number,
      latest_version: p.latest_version
    }
  end

  @doc "A version as the API shows it."
  def version_view(%Version{} = v),
    do: %{
      version: v.number,
      display_name: v.display_name,
      instructions: v.instructions,
      procedures: v.procedures,
      tools: v.tools,
      model: v.model,
      delegates: v.delegates,
      withdrawn_at: v.withdrawn_at,
      created_at: v.inserted_at
    }

  defp changed(%Scope{org: org, principal: principal}, owner_org, action, profile, app, data) do
    data = Map.merge(%{name: profile && profile.name, app: app && app.name}, data)

    Audit.record!(owner_org, action,
      principal_id: if(owner_org, do: principal.id),
      user_id: principal.user_id,
      subject: profile,
      data: data
    )

    Bree.Activity.publish(org.id, "profile.changed", %{
      change: String.replace_prefix(action, "profile.", ""),
      profile: data[:profile] || data.name,
      by: principal.name
    })

    Logger.info("#{action}: #{data[:profile] || data.name}", org_id: org.id)
  end
end
