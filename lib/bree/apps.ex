defmodule Bree.Apps do
  @moduledoc """
  Connected apps (ADR 0039): outside services that vouch for their own people.
  An organization's owner registers its own app, an instance admin an instance
  app, and each organization's owner turns an app on with its tool lists.
  Turning it on adds an MCP server with auth `app`, which only the
  registration changes. Disabling an app, or turning it off, ends its tokens,
  stored credentials, event streams, pending approvals and agents' work at once.
  """

  import Ecto.Query
  require Logger
  alias Bree.{Audit, People, Repo, Scope}
  alias Bree.Accounts.Principal
  alias Bree.Apps.{Access, App, Keys, Tokens}
  alias Bree.MCP.{HTTP, Server}
  alias Bree.People.User

  @name ~r/^[a-z][a-z0-9-]{0,31}$/
  @tool ~r/^[A-Za-z0-9_.-]{1,128}$/
  @profile ~r/^[a-z0-9][a-z0-9._-]{0,62}$/
  @domain ~r/^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$/
  @tool_lists ~w(tools tools_without_asking unattended_tools)

  @doc "Whether a name can be an app profile's: what an app may register."
  def profile_name?(name), do: is_binary(name) and name =~ @profile

  @doc "Whether `principal` may change what belongs to the app."
  def authorize_change(principal, %App{} = app),
    do: may_change(principal, app, instance_admin?(principal))

  @doc "The organization's own apps and the instance's, by name."
  def list(%Scope{org: org}) do
    Repo.with_org(org.id, fn ->
      Repo.all(from a in App, where: a.org_id == ^org.id or is_nil(a.org_id), order_by: a.name)
    end)
  end

  @doc "One app the organization can see, by name."
  def fetch(%Scope{org: org}, name) do
    case is_binary(name) && Repo.with_org(org.id, fn -> Repo.get_by(App, name: name) end) do
      %App{org_id: owner} = app when owner in [nil, org.id] -> {:ok, app}
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Registers an app. An organization's own app is turned on there at once with
  the lists given; an instance app takes none, since each organization gives
  its own.
  """
  def register(%Scope{org: org, principal: principal} = scope, attrs) do
    instance? = attrs["instance"] == true
    admin? = instance_admin?(principal)

    with :ok <- may_register(principal, instance?, admin?),
         {:ok, name} <- name(attrs["name"]),
         {:ok, keys} <- keys(attrs),
         {:ok, url} <- mcp_url(attrs["mcp_url"]),
         {:ok, profiles} <- list_of(attrs["profiles"], @profile, "profiles"),
         {:ok, domains} <- domains(attrs, admin?),
         {:ok, lists} <- initial_lists(attrs, instance?) do
      app_org = if instance?, do: nil, else: org.id

      result =
        in_scope(app_org, fn ->
          Repo.transact(fn ->
            with {:ok, app} <-
                   %App{
                     org_id: app_org,
                     name: name,
                     mcp_url: url,
                     profiles: profiles,
                     link_email_domains: domains,
                     created_by_id: principal.user_id
                   }
                   |> Ecto.Changeset.change(keys)
                   |> Ecto.Changeset.unique_constraint(:name)
                   |> Repo.insert()
                   |> taken(name),
                 :ok <- turn_on_at_once(scope, app, lists) do
              changed(scope, app, "app.registered")
              {:ok, app}
            end
          end)
        end)

      with {:ok, app} <- result, do: {:ok, Keys.prefetch(app)}
    end
  end

  @doc """
  Changes an app's keys, MCP URL, profiles or linking domains. Only an
  instance admin sets the domains, and new keys from anyone else clear them. A
  new MCP URL drops the stored credentials.
  """
  def update(%Scope{principal: principal} = scope, name, attrs) do
    admin? = instance_admin?(principal)

    with {:ok, app} <- fetch(scope, name),
         :ok <- may_update(principal, app, attrs, admin?),
         {:ok, keys} <- changed_keys(attrs),
         {:ok, url} <- mcp_url(Map.get(attrs, "mcp_url", app.mcp_url)),
         {:ok, profiles} <-
           list_of(Map.get(attrs, "profiles", app.profiles), @profile, "profiles"),
         {:ok, domains} <- domains(attrs, admin?, app.link_email_domains) do
      domains = if keys != %{} and not admin?, do: [], else: domains

      changes =
        keys
        |> Map.merge(%{mcp_url: url, profiles: profiles, link_email_domains: domains})
        |> Enum.reject(fn {k, v} -> Map.get(app, k) == v end)
        |> Map.new()

      if changes == %{} do
        {:ok, app}
      else
        {:ok, app} =
          in_scope(app.org_id, fn ->
            Repo.transact(fn ->
              lock(app.id)
              app = app |> Ecto.Changeset.change(changes) |> Repo.update!()

              if Map.has_key?(changes, :mcp_url) do
                Repo.update_all(servers_of(app),
                  set: [
                    url: app.mcp_url,
                    tools_expire_at: nil,
                    protocol_version: nil,
                    updated_at: DateTime.utc_now()
                  ]
                )

                Tokens.drop_credentials(app.id)
              end

              changed(scope, app, "app.changed", %{changed: Map.keys(changes)})
              {:ok, app}
            end)
          end)

        {:ok, Keys.prefetch(app)}
      end
    end
  end

  @doc "Turns an app on in the organization, or replaces its tool lists. Owners only."
  def put_access(%Scope{org: org, principal: %{role: "owner"}} = scope, name, attrs) do
    with {:ok, app} <- fetch(scope, name),
         {:ok, lists} <- lists(attrs) do
      Repo.with_org(org.id, fn ->
        Repo.transact(fn ->
          with :ok <- turn_on(scope, app, lists) do
            changed(scope, app, "app.access_set", lists)
            {:ok, app}
          end
        end)
      end)
    end
  end

  def put_access(_scope, _name, _attrs), do: {:error, :not_an_owner}

  @doc "Turns an app off in the organization. Owners only."
  def remove_access(%Scope{org: org, principal: %{role: "owner"}} = scope, name) do
    with {:ok, app} <- fetch(scope, name) do
      Repo.with_org(org.id, fn ->
        Repo.transact(fn ->
          lock(app.id)

          case Repo.delete_all(
                 from a in Access, where: a.app_id == ^app.id and a.org_id == ^org.id
               ) do
            {0, _} ->
              {:error, :not_found}

            _ ->
              Repo.delete_all(where(servers_of(app), [s], s.org_id == ^org.id))
              Tokens.revoke(app.id, org.id)
              changed(scope, app, "app.access_removed")
              {:ok, app}
          end
        end)
      end)
    end
  end

  def remove_access(_scope, _name), do: {:error, :not_an_owner}

  @doc "Disables an app everywhere it is on."
  def disable(scope, name), do: set_disabled(scope, name, DateTime.utc_now(), "app.disabled")

  @doc "Enables a disabled app. Nothing that disabling ended comes back."
  def enable(scope, name), do: set_disabled(scope, name, nil, "app.enabled")

  defp set_disabled(%Scope{principal: principal} = scope, name, at, action) do
    with {:ok, app} <- fetch(scope, name),
         :ok <- may_change(principal, app, instance_admin?(principal)) do
      in_scope(app.org_id, fn ->
        Repo.transact(fn ->
          lock(app.id)
          app = app |> Ecto.Changeset.change(disabled_at: at) |> Repo.update!()
          if at, do: Tokens.revoke(app.id)
          changed(scope, app, action)
          {:ok, app}
        end)
      end)
    end
  end

  @doc "The organization's access row for an app, or nil when it is off."
  def access(%Scope{org: org}, %App{id: id}),
    do: Repo.with_org(org.id, fn -> Repo.get_by(Access, org_id: org.id, app_id: id) end)

  @doc "Holds off token exchanges for an app until the transaction ends."
  def lock(app_id),
    do: Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["app:" <> app_id])

  @doc "Lets exchanges run together, and waits for a change to the app."
  def lock_shared(app_id),
    do:
      Repo.query!("SELECT pg_advisory_xact_lock_shared(hashtextextended($1, 0))", [
        "app:" <> app_id
      ])

  @doc "The app as the API shows it: key ids, never keys."
  def view(%Scope{org: org} = scope, %App{} = app) do
    access = access(scope, app)

    %{
      id: app.id,
      name: app.name,
      scope: if(app.org_id, do: "organization", else: "instance"),
      jwks_url: app.jwks_url,
      keys: Keys.ids(app),
      mcp_url: app.mcp_url,
      profiles: app.profiles,
      link_email_domains: app.link_email_domains,
      disabled_at: app.disabled_at,
      created_at: app.inserted_at,
      access:
        access &&
          %{
            tools: access.tools,
            tools_without_asking: access.tools_without_asking,
            unattended_tools: access.unattended_tools,
            enabled_by: principal_name(org.id, access.enabled_by_id),
            enabled_at: access.enabled_at
          }
    }
  end

  defp principal_name(_org_id, nil), do: nil

  defp principal_name(org_id, id),
    do:
      Repo.with_org(org_id, fn ->
        Repo.one(from p in Principal, where: p.id == ^id, select: p.name)
      end)

  defp in_scope(nil, fun), do: Repo.system(fun)
  defp in_scope(org_id, fun), do: Repo.with_org(org_id, fun)

  defp instance_admin?(%{user_id: nil}), do: false
  defp instance_admin?(%{user_id: id}), do: People.instance_admin?(%User{id: id})

  defp may_register(_principal, true, true), do: :ok
  defp may_register(_principal, true, false), do: {:error, :not_instance_admin}
  defp may_register(%{role: "owner"}, false, _admin?), do: :ok
  defp may_register(_principal, false, _admin?), do: {:error, :not_an_owner}

  defp may_change(_principal, %App{org_id: nil}, true), do: :ok
  defp may_change(_principal, %App{org_id: nil}, false), do: {:error, :not_instance_admin}
  defp may_change(%{role: "owner"}, _app, _admin?), do: :ok
  defp may_change(_principal, _app, _admin?), do: {:error, :not_an_owner}

  defp may_update(principal, app, attrs, admin?) do
    only_domains? = Map.keys(attrs) == ["link_email_domains"]

    cond do
      Map.has_key?(attrs, "link_email_domains") and not admin? -> {:error, :not_instance_admin}
      only_domains? and admin? -> :ok
      true -> may_change(principal, app, admin?)
    end
  end

  defp name(name) when is_binary(name) do
    if name =~ @name,
      do: {:ok, name},
      else:
        {:error,
         {:invalid,
          "an app's name is lowercase letters, digits and -, starting with a letter, at most 32 characters"}}
  end

  defp name(_), do: {:error, {:invalid, "name the app"}}

  defp taken({:error, %Ecto.Changeset{}}, name),
    do: {:error, {:invalid, "there's already an app named #{name}; names aren't reused"}}

  defp taken(ok, _name), do: ok

  defp keys(%{"jwks_url" => url, "jwks" => jwks}) when url != nil and jwks != nil,
    do: {:error, {:invalid, "give jwks_url or jwks, not both"}}

  defp keys(%{"jwks_url" => url}) when url != nil do
    case HTTP.check_url(url) do
      {:ok, _} -> {:ok, new_keys(url, nil)}
      {:error, e} -> {:error, {:invalid, e}}
    end
  end

  defp keys(%{"jwks" => jwks}) when jwks != nil do
    case Keys.check(jwks) do
      :ok -> {:ok, new_keys(nil, jwks)}
      {:error, e} -> {:error, {:invalid, e}}
    end
  end

  defp keys(_), do: {:error, {:invalid, "give the app's public keys: jwks_url or jwks"}}

  defp changed_keys(attrs) do
    if Map.has_key?(attrs, "jwks_url") or Map.has_key?(attrs, "jwks"),
      do: keys(attrs),
      else: {:ok, %{}}
  end

  defp new_keys(url, jwks),
    do: %{
      jwks_url: url,
      jwks: jwks,
      fetched_jwks: nil,
      jwks_fetched_at: nil,
      jwks_tried_at: nil
    }

  defp mcp_url(url) do
    case HTTP.check_url(url) do
      {:ok, _} -> {:ok, url}
      {:error, e} -> {:error, {:invalid, "mcp_url: " <> e}}
    end
  end

  defp list_of(nil, _pattern, _field), do: {:ok, []}

  defp list_of(list, pattern, field) do
    if is_list(list) and length(list) <= 200 and
         Enum.all?(list, &(is_binary(&1) and &1 =~ pattern)),
       do: {:ok, Enum.uniq(list)},
       else: {:error, {:invalid, "#{field} is a list of names"}}
  end

  defp domains(attrs, admin?, current \\ []) do
    case Map.fetch(attrs, "link_email_domains") do
      :error ->
        {:ok, current}

      {:ok, list} when list in [nil, []] ->
        {:ok, []}

      {:ok, list} ->
        if admin?,
          do: list_of(list, @domain, "link_email_domains"),
          else: {:error, :not_instance_admin}
    end
  end

  defp lists(attrs) do
    with {:ok, tools} <- list_of(attrs["tools"], @tool, "tools"),
         {:ok, unasked} <-
           list_of(attrs["tools_without_asking"], @tool, "tools_without_asking"),
         {:ok, unattended} <- list_of(attrs["unattended_tools"], @tool, "unattended_tools") do
      if unasked -- tools == [],
        do: {:ok, %{tools: tools, tools_without_asking: unasked, unattended_tools: unattended}},
        else: {:error, {:invalid, "tools_without_asking names tools that aren't in tools"}}
    end
  end

  defp initial_lists(attrs, false), do: lists(attrs)

  defp initial_lists(attrs, true) do
    if Enum.all?(@tool_lists, &(attrs[&1] in [nil, []])),
      do: {:ok, nil},
      else:
        {:error,
         {:invalid,
          "an instance app's tool lists are each organization's: bree apps access set <name>"}}
  end

  defp turn_on_at_once(_scope, _app, nil), do: :ok
  defp turn_on_at_once(scope, app, lists), do: turn_on(scope, app, lists)

  defp turn_on(%Scope{org: org, principal: principal}, app, lists) do
    lock(app.id)

    with :ok <- server(org.id, principal, app) do
      case Repo.get_by(Access, org_id: org.id, app_id: app.id) do
        nil ->
          Repo.insert!(
            struct(
              Access,
              Map.merge(lists, %{
                org_id: org.id,
                app_id: app.id,
                enabled_by_id: principal.id,
                enabled_at: DateTime.utc_now()
              })
            )
          )

        access ->
          access |> Ecto.Changeset.change(lists) |> Repo.update!()
      end

      :ok
    end
  end

  defp server(org_id, principal, app) do
    cond do
      Repo.exists?(where(servers_of(app), [s], s.org_id == ^org_id)) ->
        :ok

      Repo.exists?(from s in Server, where: s.org_id == ^org_id and s.name == ^app.name) ->
        {:error,
         {:invalid, "there's already an MCP server named #{app.name}, which the app needs"}}

      Repo.exists?(
        from e in Bree.Extensions.Extension, where: e.org_id == ^org_id and e.name == ^app.name
      ) ->
        {:error, {:invalid, "#{app.name} is an extension's name, which namespaces its tools"}}

      true ->
        Repo.insert!(%Server{
          org_id: org_id,
          name: app.name,
          url: app.mcp_url,
          auth: "app",
          kinds: [],
          created_by_id: principal.id
        })

        :ok
    end
  end

  defp servers_of(%App{name: name}),
    do: from(s in Server, where: s.name == ^name and s.auth == "app")

  defp changed(%Scope{org: org, principal: principal}, app, action, extra \\ %{}) do
    per_org? = action in ["app.access_set", "app.access_removed"] or app.org_id != nil
    data = Map.merge(%{name: app.name, mcp_url: app.mcp_url, jwks_url: app.jwks_url}, extra)

    Audit.record!(if(per_org?, do: org.id), action,
      principal_id: if(per_org?, do: principal.id),
      user_id: principal.user_id,
      subject: app,
      data: data
    )

    Bree.Activity.publish(org.id, "app.changed", %{
      change: String.replace_prefix(action, "app.", ""),
      app: app.name,
      by: principal.name
    })

    Logger.info("#{action}: #{app.name}", org_id: org.id)
  end
end
