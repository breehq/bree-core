defmodule Bree.MCP.Servers do
  @moduledoc """
  MCP servers an organization registers, and the tools agents get from them
  (ADR 0018). Owners register a server by name and URL with how the core
  authenticates to it and which kinds of agent get its tools. Every tool it
  lists, now or later, is offered to those agents as `<server>__<tool>`,
  through the core's tool gateway, subject to the tool policy.

  The core holds the credential and adds it to each call it forwards: an
  organization secret, or the OAuth tokens of the person the agent acts for.
  Agents and their sandboxes never see it.

  A server's tool list is cached for as long as the server says (`ttlMs`;
  five minutes when it says nothing), shared unless it says the list is
  private to the person who listed it, and fetched again when stale. A
  listing that fails keeps the last list and records why. When a server's
  tools change, the change is audited and on the activity feed. Bree's tool
  gateway answers each request on its own, so it can't push
  `notifications/tools/list_changed`: agents see new tools when their harness
  lists tools again.

  Config (`:bree, Bree.MCP`): `call_timeout_ms` (60s), `list_timeout_ms`
  (15s), `default_ttl_ms` (5 minutes), and those of `Bree.MCP.HTTP`.
  """

  import Ecto.Query
  require Logger
  alias Bree.{Audit, Repo, Scope}
  alias Bree.Accounts.Principal
  alias Bree.Apps.{Access, App, Tokens}
  alias Bree.MCP.{Authorizations, Client, HTTP, OAuth, Result, Server, Sessions}
  alias Bree.Tools.Context

  @kinds ~w(front task run)
  @auths ~w(none secret person)
  @name ~r/^[a-z][a-z0-9-]*(_[a-z0-9-]+)*$/
  @refused_headers ~w(host content-length content-type accept connection transfer-encoding cookie
    mcp-protocol-version mcp-session-id mcp-method mcp-name)
  @max_description 200
  @min_ttl 10_000
  @max_ttl 86_400_000

  ## Reading

  @doc "The organization's servers, by name."
  def list(org_id) do
    Repo.with_org(org_id, fn ->
      Repo.all(from s in Server, where: s.org_id == ^org_id, order_by: s.name)
    end)
  end

  @doc "One of the organization's servers, by name."
  def fetch(org_id, name) do
    case is_binary(name) &&
           Repo.with_org(org_id, fn -> Repo.get_by(Server, org_id: org_id, name: name) end) do
      %Server{} = s -> {:ok, s}
      _ -> {:error, :not_found}
    end
  end

  ## Registering

  @doc """
  Registers a server, for an owner. `attrs`: `name`, `description` (one
  line, at most 200 characters), `url`, `auth` (`none`,
  `secret` or `person`), `secret`, `header` and `prefix` for `secret`;
  `client_id`, `client_secret` and `scopes` for `person`; `kinds`.
  `redirect_uri` is where people's authorizations come back to, for
  `person`.
  """
  def register(%Scope{org: org, principal: %{role: "owner"} = owner} = scope, attrs, redirect_uri) do
    Repo.with_org(org.id, fn ->
      with {:ok, name} <- name(org.id, attrs["name"]),
           {:ok, fields} <- fields(org.id, %Server{auth: nil}, attrs),
           {:ok, fields} <- oauth(org.id, fields, attrs, redirect_uri) do
        server =
          Repo.insert!(
            struct(
              Server,
              Map.merge(fields, %{
                id: fields[:id] || UUIDv7.generate(),
                org_id: org.id,
                name: name,
                created_by_id: owner.id
              })
            )
          )

        changed(org.id, owner, "mcp.server_registered", server)
        {:ok, after_change(scope, server)}
      end
    end)
  end

  def register(_scope, _attrs, _redirect_uri), do: {:error, :not_an_owner}

  @doc "Changes a server's description, URL, kinds or authentication details, for an owner."
  def update(
        %Scope{org: org, principal: %{role: "owner"} = owner} = scope,
        name,
        attrs,
        redirect_uri
      ) do
    Repo.with_org(org.id, fn ->
      with {:ok, server} <- fetch(org.id, name),
           :ok <- not_an_apps(server),
           :ok <- no_auth_change(server, attrs),
           {:ok, fields} <- fields(org.id, server, Map.put(attrs, "auth", server.auth)),
           {:ok, fields} <- reoauth(org.id, server, fields, attrs, redirect_uri) do
        changes =
          fields
          |> Map.delete(:id)
          |> Enum.reject(fn {k, v} -> Map.get(server, k) == v end)
          |> Map.new()

        changes =
          if Map.has_key?(changes, :url),
            do: Map.merge(changes, %{tools_expire_at: nil, protocol_version: nil}),
            else: changes

        if changes == %{} do
          {:ok, server}
        else
          server = server |> Ecto.Changeset.change(changes) |> Repo.update!()
          Sessions.forget(server)
          changed(org.id, owner, "mcp.server_changed", server, Map.keys(changes))
          {:ok, after_change(scope, server)}
        end
      end
    end)
  end

  def update(_scope, _name, _attrs, _redirect_uri), do: {:error, :not_an_owner}

  defp not_an_apps(%Server{auth: "app", name: name}),
    do:
      {:error,
       {:invalid, "#{name} is a connected app's server; change it with: bree apps update #{name}"}}

  defp not_an_apps(_server), do: :ok

  defp no_auth_change(server, attrs) do
    if Map.get(attrs, "auth", server.auth) == server.auth,
      do: :ok,
      else:
        {:error, {:invalid, "a server's authentication can't change; remove it and add it again"}}
  end

  @doc "Removes a server and everyone's authorizations at it, for an owner."
  def remove(%Scope{org: org, principal: %{role: "owner"} = owner}, name) do
    Repo.with_org(org.id, fn ->
      with {:ok, server} <- fetch(org.id, name),
           :ok <- not_an_apps(server) do
        Repo.delete!(server)
        Sessions.forget(server)
        changed(org.id, owner, "mcp.server_removed", server)
        {:ok, server}
      end
    end)
  end

  def remove(_scope, _name), do: {:error, :not_an_owner}

  # A server that needs no person is listed at once, so the owner sees its tools or why not.
  defp after_change(%Scope{principal: owner}, %Server{auth: auth} = server) do
    if auth != "person" or Authorizations.get(server, owner.id),
      do: refresh_shared(server, owner)

    Repo.get!(Server, server.id)
  end

  defp name(org_id, name) when is_binary(name) do
    cond do
      not (name =~ @name) or String.length(name) > 32 ->
        {:error,
         {:invalid,
          "a server's name is lowercase letters, digits, - and single _, starting with a letter, at most 32 characters"}}

      Repo.exists?(from s in Server, where: s.org_id == ^org_id and s.name == ^name) ->
        {:error, {:invalid, "there's already a server named #{name}"}}

      Repo.exists?(
        from e in Bree.Extensions.Extension, where: e.org_id == ^org_id and e.name == ^name
      ) ->
        {:error, {:invalid, "#{name} is an extension's name, which namespaces its tools"}}

      true ->
        {:ok, name}
    end
  end

  defp name(_, _), do: {:error, {:invalid, "name the server"}}

  defp fields(org_id, current, attrs) do
    with {:ok, url} <- url(Map.get(attrs, "url", current.url)),
         {:ok, description} <- description(Map.get(attrs, "description", current.description)),
         {:ok, auth} <- auth(attrs["auth"]),
         {:ok, kinds} <- kinds(Map.get(attrs, "kinds", current.kinds || ["front", "task"])),
         {:ok, secret} <- secret_fields(org_id, auth, current, attrs),
         {:ok, scopes} <- scopes(Map.get(attrs, "scopes", current.scopes || [])),
         :ok <- person_only(auth, attrs) do
      {:ok,
       Map.merge(
         %{url: url, description: description, auth: auth, kinds: kinds, scopes: scopes},
         secret
       )}
    end
  end

  defp description(nil), do: {:ok, nil}

  defp description(text) when is_binary(text) do
    text = String.trim(text)

    cond do
      text == "" ->
        {:ok, nil}

      text =~ ~r/[\x00-\x1f\x7f]/ ->
        {:error, {:invalid, "a description is one line of text"}}

      String.length(text) > @max_description ->
        {:error, {:invalid, "a description is at most #{@max_description} characters"}}

      true ->
        {:ok, text}
    end
  end

  defp description(_), do: {:error, {:invalid, "a description is text"}}

  defp url(url) do
    case HTTP.check_url(url) do
      {:ok, _} -> {:ok, url}
      {:error, e} -> {:error, {:invalid, e}}
    end
  end

  defp auth(a) when a in @auths, do: {:ok, a}
  defp auth(nil), do: {:ok, "none"}
  defp auth(_), do: {:error, {:invalid, "auth is none, secret or person"}}

  defp kinds(list) when is_list(list) and list != [] do
    if Enum.all?(list, &(&1 in @kinds)),
      do: {:ok, list |> Enum.uniq() |> Enum.sort()},
      else: {:error, {:invalid, "kinds are front, task or run"}}
  end

  defp kinds(_), do: {:error, {:invalid, "name at least one kind of agent: front, task or run"}}

  defp scopes(list) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) and &1 =~ ~r/^[\x21\x23-\x5B\x5D-\x7E]+$/)),
      do: {:ok, Enum.uniq(list)},
      else: {:error, {:invalid, "scopes are OAuth scope names"}}
  end

  defp scopes(_), do: {:error, {:invalid, "scopes is a list"}}

  defp secret_fields(org_id, "secret", current, attrs) do
    name = Map.get(attrs, "secret", current.secret_name)

    header =
      attrs
      |> Map.get("header", current.header || "authorization")
      |> to_string()
      |> String.downcase()

    prefix =
      Map.get(
        attrs,
        "prefix",
        current.prefix || if(header == "authorization", do: "Bearer ", else: "")
      )

    cond do
      not is_binary(name) ->
        {:error, {:invalid, "name the organization secret to send (secret)"}}

      not match?(%{kind: "secret"}, Bree.Secrets.get(org_id, name)) ->
        {:error,
         {:invalid,
          "the organization has no secret named #{name}; an owner sets it with bree secrets set"}}

      not (header =~ ~r/^[a-z0-9!#$%&'*+.^_`|~-]+$/) or header in @refused_headers ->
        {:error,
         {:invalid,
          "#{header} can't carry the secret; use authorization or a header of the server's own"}}

      not is_binary(prefix) or prefix =~ ~r/[\r\n]/ ->
        {:error, {:invalid, "prefix is text on one line"}}

      true ->
        {:ok, %{secret_name: name, header: header, prefix: prefix}}
    end
  end

  defp secret_fields(_org_id, _auth, _current, attrs) do
    if Enum.any?(~w(secret header prefix), &Map.has_key?(attrs, &1)),
      do: {:error, {:invalid, "secret, header and prefix are for auth secret"}},
      else: {:ok, %{secret_name: nil, header: nil, prefix: nil}}
  end

  defp person_only("person", _attrs), do: :ok

  defp person_only(_auth, attrs) do
    if Enum.any?(~w(client_id client_secret scopes), &Map.has_key?(attrs, &1)),
      do: {:error, {:invalid, "client_id, client_secret and scopes are for auth person"}},
      else: :ok
  end

  defp oauth(org_id, %{auth: "person"} = fields, attrs, redirect_uri) do
    id = UUIDv7.generate()

    with {:ok, meta} <- discover(fields.url),
         {:ok, client_id, secret} <- client(meta, attrs, redirect_uri) do
      {:ok,
       Map.merge(fields, %{
         id: id,
         oauth: Map.put(meta, "redirect_uri", redirect_uri),
         client_id: client_id,
         client_secret: secret && Bree.Secrets.seal(org_id, "mcp_client_secret:" <> id, secret)
       })}
    end
  end

  defp oauth(_org_id, fields, _attrs, _redirect_uri), do: {:ok, fields}

  # Bree's client is kept unless the authorization server or the client given changed.
  defp reoauth(_org_id, %Server{auth: "person"} = server, fields, attrs, redirect_uri) do
    url_changed? = fields.url != server.url
    client_given? = Map.has_key?(attrs, "client_id")

    if url_changed? or client_given? do
      with {:ok, meta} <- discover(fields.url) do
        same_issuer? = meta["issuer"] == server.oauth["issuer"]

        cond do
          client_given? ->
            secret = attrs["client_secret"]

            {:ok,
             Map.merge(fields, %{
               oauth: Map.put(meta, "redirect_uri", redirect_uri),
               client_id: attrs["client_id"],
               client_secret:
                 secret &&
                   Bree.Secrets.seal(server.org_id, "mcp_client_secret:" <> server.id, secret)
             })}

          same_issuer? ->
            {:ok,
             Map.put(fields, :oauth, Map.merge(server.oauth, Map.delete(meta, "redirect_uri")))}

          true ->
            with {:ok, client_id, secret} <- client(meta, %{}, redirect_uri) do
              {:ok,
               Map.merge(fields, %{
                 oauth: Map.put(meta, "redirect_uri", redirect_uri),
                 client_id: client_id,
                 client_secret:
                   secret &&
                     Bree.Secrets.seal(server.org_id, "mcp_client_secret:" <> server.id, secret)
               })}
            end
        end
      end
    else
      {:ok, fields}
    end
  end

  defp reoauth(_org_id, _server, fields, _attrs, _redirect_uri), do: {:ok, fields}

  defp discover(url) do
    www =
      case Client.request(
             %Server{id: "discovery", url: url},
             [],
             :discovery,
             "tools/list",
             %{},
             timeout_ms: list_timeout()
           ) do
        {:error, {:unauthorized, header}} -> header
        _ -> nil
      end

    case OAuth.discover(url, www) do
      {:ok, meta} -> {:ok, meta}
      {:error, e} -> {:error, {:invalid, "the server's OAuth can't be used: #{e}"}}
    end
  end

  defp client(meta, attrs, redirect_uri) do
    case attrs["client_id"] do
      id when is_binary(id) and id != "" ->
        {:ok, id, attrs["client_secret"]}

      _ ->
        case OAuth.register(meta, redirect_uri) do
          {:ok, id, secret} -> {:ok, id, secret}
          {:error, e} -> {:error, {:invalid, e}}
        end
    end
  end

  defp changed(org_id, owner, action, server, changed \\ nil) do
    data =
      %{
        name: server.name,
        description: server.description,
        url: server.url,
        auth: server.auth,
        kinds: server.kinds
      }
      |> then(&if(changed, do: Map.put(&1, :changed, changed), else: &1))

    Audit.record!(org_id, action, principal_id: owner.id, subject: server, data: data)

    Bree.Activity.publish(org_id, "mcp.changed", %{
      change: String.replace_prefix(action, "mcp.", ""),
      server: server.name,
      by: owner.name
    })

    Logger.info("#{action}: #{server.name}", org_id: org_id, mcp_server: server.name)
  end

  ## Credentials

  # The headers that authenticate the core to the server as `principal`, and
  # the key its legacy sessions are kept under.
  defp credential(%Server{auth: "none"}, _principal), do: {:ok, [], :shared}

  defp credential(%Server{auth: "secret"} = s, _principal) do
    case Bree.Secrets.reveal(s.org_id, s.secret_name) do
      {:ok, value, _} ->
        {:ok, [{s.header, s.prefix <> value}], :shared}

      _ ->
        {:error,
         "the organization secret #{s.secret_name} it authenticates with is gone; an owner sets it again"}
    end
  end

  defp credential(%Server{auth: "person"} = s, nil),
    do:
      {:error,
       "#{s.name} acts as the person you work for, and nobody is directing your work right now"}

  defp credential(%Server{auth: "person"} = s, %Principal{id: id, kind: "human"}) do
    case Authorizations.access(s, id) do
      {:ok, token} -> {:ok, [{"authorization", "Bearer " <> token}], {:person, id}}
      {:error, :not_linked} -> {:error, :not_linked}
      {:error, e} -> {:error, "renewing the authorization at #{s.name} failed: #{e}"}
    end
  end

  defp credential(%Server{auth: "person"} = s, _principal),
    do: {:error, "#{s.name} acts as a person, and you're not working for one"}

  defp credential(%Server{auth: "app"} = s, {conversation_id, %Principal{id: id} = principal}) do
    with %App{disabled_at: nil, id: app_id} <- Repo.get_by(App, name: s.name),
         {:ok, value} <- Tokens.credential(s.org_id, app_id, conversation_id, principal) do
      {:ok, [{"authorization", "Bearer " <> value}], {:app, conversation_id, id}}
    else
      _ ->
        {:error,
         {:delegation,
          "#{s.name} acts only with what the app delegated for the person you act for, and there " <>
            "is none that's current: they have to come back to the app."}}
    end
  end

  defp credential(%Server{auth: "app"} = s, _caller),
    do:
      {:error,
       {:delegation,
        "#{s.name} acts for whoever you work for, and nobody is directing your work right now"}}

  ## Listing

  @doc """
  The tools agents of the caller's kind get from the organization's servers,
  as tool maps. Each carries its server as `mcp_server`.
  """
  def tools_for(%Context{org: org} = ctx),
    do: Enum.flat_map(list(org.id), &server_tools(ctx, &1))

  @doc "The tools the caller gets from one server, as tool maps; none for another kind of agent."
  def server_tools(_ctx, %Server{auth: "app"}), do: []

  def server_tools(%Context{agent: agent} = ctx, %Server{} = server) do
    if agent.kind in server.kinds,
      do: tool_maps(server, tools(server, ctx.principal)),
      else: []
  end

  @doc """
  The connected app's tools for an agent in its conversation, as tool maps:
  those the organization listed for whoever the agent acts for (ADR 0039).
  None once the app is off or disabled.
  """
  def app_tools(%Context{org: org, agent: agent, principal: principal}) do
    Repo.with_org(org.id, fn ->
      with %App{disabled_at: nil} = app <- Repo.get(App, agent.app_id),
           %Access{} = access <- Repo.get_by(Access, org_id: org.id, app_id: app.id),
           %Server{} = server <-
             Repo.get_by(Server, org_id: org.id, name: app.name, auth: "app") do
        server = %{server | url: app.mcp_url}
        listed = listed(access, principal)
        caller = principal || Tokens.holder(org.id, agent.conversation_id)
        tools = tools(server, {agent.conversation_id, caller})
        tool_maps(server, Enum.filter(tools, &(&1["name"] in listed)))
      else
        _ -> []
      end
    end)
  end

  defp listed(access, nil), do: access.tools ++ access.unattended_tools
  defp listed(access, %Principal{kind: "human"}), do: access.tools
  defp listed(access, %Principal{kind: "app"}), do: access.unattended_tools
  defp listed(_access, _principal), do: []

  defp tool_maps(server, tools) do
    for tool <- tools do
      %{
        name: server.name <> "__" <> tool["name"],
        description: "[#{server.name} MCP server] " <> (tool["description"] || ""),
        input_schema: tool["inputSchema"] || %{"type" => "object"},
        call: fn ctx, args -> call(ctx, server, tool, args) end,
        mcp_server: server
      }
    end
  end

  @doc """
  Whether the person in `principal` has linked their account at a server
  that acts as each person.
  """
  def linked?(%Server{auth: "person"} = s, %Principal{id: id, kind: "human"}) do
    case Authorizations.get(s, id) do
      %{issuer: issuer} -> issuer == s.oauth["issuer"]
      nil -> false
    end
  end

  def linked?(_server, _principal), do: false

  @doc """
  The namespaced names of the server's tools as last fetched for
  `principal` (their private list, else the shared one), without fetching.
  """
  def known_tool_names(%Server{} = s, principal) do
    pid = principal && principal.id
    tools = (s.auth == "person" and pid != nil and Sessions.tools(s, pid)) || s.tools
    for t <- tools, do: s.name <> "__" <> t["name"]
  end

  @doc """
  The namespaced names of every tool known for the server, from its shared
  list and anyone's private one, without fetching.
  """
  def all_known_tool_names(%Server{} = s) do
    (s.tools ++ List.flatten(Sessions.all_tools(s)))
    |> Enum.map(&(s.name <> "__" <> &1["name"]))
    |> Enum.uniq()
  end

  @doc "The server's shared tool list as last fetched, namespaced."
  def cached_tools(%Server{} = s) do
    for t <- s.tools,
        do: %{
          name: s.name <> "__" <> t["name"],
          description: t["description"] || "",
          input_schema: t["inputSchema"]
        }
  end

  defp private_key(%Server{auth: "person"}, %Principal{id: id}), do: id

  defp private_key(%Server{auth: "app"}, {conversation_id, %Principal{id: id}}),
    do: {conversation_id, id}

  defp private_key(_server, _caller), do: nil

  defp tools(%Server{} = s, caller) do
    key = private_key(s, caller)
    private = key != nil and Sessions.tools(s, key)

    cond do
      private ->
        private

      fresh?(s) ->
        s.tools

      true ->
        case fetch_tools(s, caller) do
          {:ok, tools} -> tools
          {:error, _} -> s.tools
        end
    end
  end

  defp fresh?(%Server{tools_expire_at: nil}), do: false
  defp fresh?(%Server{tools_expire_at: at}), do: DateTime.after?(at, DateTime.utc_now())

  @doc """
  Fetches the server's tools now, for an owner (as themselves, for a server
  that acts as each person).
  """
  def refresh(%Scope{org: org, principal: principal}, name) do
    Repo.with_org(org.id, fn ->
      with {:ok, server} <- fetch(org.id, name),
           :ok <- not_an_apps(server) do
        case refresh_shared(server, principal) do
          {:ok, _} -> {:ok, Repo.get!(Server, server.id)}
          {:error, e} -> {:error, {:unreachable, e}}
        end
      end
    end)
  end

  defp refresh_shared(server, principal), do: fetch_tools(server, principal, force_shared: true)

  defp fetch_tools(server, caller, opts \\ []) do
    result =
      with {:ok, headers, key} <- credential(server, caller) do
        list_pages(server, headers, key, nil, [], 10)
      end

    case result do
      {:ok, tools, ttl, scope, version} ->
        tools = valid_tools(server, tools)

        private = private_key(server, caller)

        if scope == "private" and private != nil and
             not Keyword.get(opts, :force_shared, false) do
          Sessions.put_tools(server, private, tools, ttl)
        else
          store(server, tools, ttl, version)
        end

        {:ok, tools}

      {:error, :not_linked} ->
        {:error, "not linked"}

      {:error, {:delegation, why}} ->
        {:error, why}

      {:error, e} ->
        message = describe(server, e)

        Logger.warning("listing the tools of the MCP server #{server.name} failed: #{message}",
          org_id: server.org_id,
          mcp_server: server.name
        )

        server
        |> Ecto.Changeset.change(
          last_error: message,
          tools_expire_at: DateTime.add(DateTime.utc_now(), 60)
        )
        |> Repo.update!()

        {:error, message}
    end
  end

  defp list_pages(_server, _headers, _key, _cursor, _acc, 0),
    do: {:error, "it listed more than ten pages of tools"}

  defp list_pages(server, headers, key, cursor, acc, pages) do
    params = if cursor, do: %{"cursor" => cursor}, else: %{}

    case Client.request(server, headers, key, "tools/list", params, timeout_ms: list_timeout()) do
      {:ok, %{result: %{"tools" => tools} = r, version: v}} when is_list(tools) ->
        case r["nextCursor"] do
          c when is_binary(c) and c != "" ->
            list_pages(server, headers, key, c, acc ++ tools, pages - 1)

          _ ->
            {:ok, acc ++ tools, ttl(r["ttlMs"]), r["cacheScope"], v}
        end

      {:ok, _} ->
        {:error, "its tools/list answer has no tools"}

      error ->
        error
    end
  end

  defp ttl(ms) when is_integer(ms), do: ms |> max(@min_ttl) |> min(@max_ttl)
  defp ttl(_), do: config(:default_ttl_ms, 300_000)

  defp store(server, tools, ttl, version) do
    current = Repo.get(Server, server.id) || server
    now = DateTime.utc_now()

    current
    |> Ecto.Changeset.change(
      tools: tools,
      tools_fetched_at: now,
      tools_expire_at: DateTime.add(now, ttl, :millisecond),
      protocol_version: version,
      last_error: nil
    )
    |> Repo.update!()

    if current.tools_fetched_at != nil and digest(current.tools) != digest(tools) do
      before = MapSet.new(current.tools, & &1["name"])
      now_names = MapSet.new(tools, & &1["name"])

      data = %{
        server: server.name,
        added: MapSet.difference(now_names, before) |> Enum.sort(),
        removed: MapSet.difference(before, now_names) |> Enum.sort()
      }

      Audit.record!(server.org_id, "mcp.tools_changed", subject: server, data: data)
      Bree.Activity.publish(server.org_id, "mcp.tools_changed", data)

      Logger.info("the MCP server #{server.name}'s tools changed",
        org_id: server.org_id,
        mcp_server: server.name,
        added: data.added,
        removed: data.removed
      )
    end
  end

  defp digest(tools), do: :erlang.phash2(Enum.sort_by(tools, & &1["name"]))

  # Tools whose names don't fit, or whose x-mcp-header annotations are invalid, are left out.
  defp valid_tools(server, tools) do
    Enum.filter(tools, fn t ->
      cond do
        not (is_map(t) and is_binary(t["name"]) and t["name"] =~ ~r/^[A-Za-z0-9_.-]+$/) ->
          skip(server, t, "its name isn't one an MCP client can use")

        String.length(server.name <> "__" <> t["name"]) > 128 ->
          skip(server, t, "its name is too long once namespaced")

        match?({:error, _}, param_headers(t["inputSchema"], %{})) ->
          {:error, why} = param_headers(t["inputSchema"], %{})
          skip(server, t, why)

        true ->
          true
      end
    end)
  end

  defp skip(server, t, why) do
    Logger.warning(
      "the MCP server #{server.name}'s tool #{inspect(is_map(t) && t["name"])} is left out: #{why}",
      org_id: server.org_id,
      mcp_server: server.name
    )

    false
  end

  ## Calling

  @doc false
  def call(%Context{} = ctx, %Server{} = server, tool, args) do
    with {:ok, param_headers} <- param_headers(tool["inputSchema"], args) do
      forward(ctx, server, tool, args, param_headers, true)
    end
  end

  defp caller(%Server{auth: "app"}, ctx), do: {ctx.agent.conversation_id, ctx.principal}
  defp caller(_server, ctx), do: ctx.principal

  defp forward(ctx, server, tool, args, param_headers, retry?) do
    case credential(server, caller(server, ctx)) do
      {:ok, headers, key} ->
        case Client.request(
               server,
               headers,
               key,
               "tools/call",
               %{"name" => tool["name"], "arguments" => args},
               name: tool["name"],
               param_headers: param_headers,
               timeout_ms: config(:call_timeout_ms, 60_000)
             ) do
          {:ok, %{result: result}} ->
            {:ok, result(server, result)}

          {:error, {:unauthorized, _}} when retry? and server.auth == "person" ->
            case Authorizations.renew(server, ctx.principal.id) do
              {:ok, _} ->
                forward(ctx, server, tool, args, param_headers, false)

              {:error, :not_linked} ->
                {:error, not_linked(server, ctx)}

              {:error, e} ->
                {:error, "#{server.name} refused the authorization, and renewing it failed: #{e}"}
            end

          {:error, {:unauthorized, _}} when server.auth == "app" ->
            {:error,
             "#{server.name} refused what the app delegated for this person: they have to come " <>
               "back to the app."}

          {:error, {:unauthorized, _}} ->
            {:error,
             "#{server.name} refused Bree's credential; an owner should check how it authenticates"}

          {:error, e} ->
            {:error, "the #{server.name} MCP server failed: #{describe(server, e)}"}
        end

      {:error, :not_linked} ->
        {:error, not_linked(server, ctx)}

      {:error, {:delegation, message}} ->
        {:error, message}

      {:error, message} ->
        {:error, message}
    end
  end

  defp not_linked(server, ctx),
    do:
      "#{server.name} acts as the person you work for, #{ctx.principal.name}, who hasn't linked their account there. " <>
        "Ask them to run: bree mcp link #{server.name}"

  defp result(server, %{"content" => content} = r) when is_list(content) do
    content =
      if content == [] and Map.has_key?(r, "structuredContent"),
        do: [%{"type" => "text", "text" => Jason.encode!(r["structuredContent"])}],
        else: content

    %Result{
      content: [%{"type" => "text", "text" => Result.provenance(server.name)} | content],
      error?: r["isError"] == true,
      bytes: byte_size(Jason.encode!(r))
    }
  end

  defp result(server, r) do
    %Result{
      content: [
        %{"type" => "text", "text" => Result.provenance(server.name)},
        %{"type" => "text", "text" => Jason.encode!(r)}
      ],
      bytes: byte_size(Jason.encode!(r))
    }
  end

  @doc false
  # The tool's x-mcp-header annotations, as headers for these arguments.
  def param_headers(schema, args) when is_map(schema) do
    found = annotations(schema, [])
    all = count_key(schema)

    cond do
      length(found) != all ->
        {:error, "an x-mcp-header annotation is somewhere it can't be"}

      Enum.any?(found, fn {_, h, prop} -> not valid_param?(h, prop) end) ->
        {:error, "an x-mcp-header annotation is invalid"}

      found |> Enum.map(fn {_, h, _} -> String.downcase(h) end) |> Enum.uniq() |> length() !=
          length(found) ->
        {:error, "two x-mcp-header annotations name the same header"}

      true ->
        headers = for {path, h, _} <- found, v = get_in(args, path), v != nil, do: {h, v}
        {:ok, headers}
    end
  end

  def param_headers(_schema, _args), do: {:ok, []}

  defp annotations(%{"properties" => props}, path) when is_map(props) do
    Enum.flat_map(props, fn {k, p} ->
      here =
        case p do
          %{"x-mcp-header" => h} -> [{path ++ [k], h, p}]
          _ -> []
        end

      here ++ if(is_map(p), do: annotations(p, path ++ [k]), else: [])
    end)
  end

  defp annotations(_, _), do: []

  defp count_key(m) when is_map(m),
    do:
      Enum.reduce(m, 0, fn {k, v}, n ->
        n + if(k == "x-mcp-header", do: 1, else: 0) + count_key(v)
      end)

  defp count_key(l) when is_list(l), do: Enum.reduce(l, 0, &(count_key(&1) + &2))
  defp count_key(_), do: 0

  defp valid_param?(h, prop) do
    is_binary(h) and h =~ ~r/^[A-Za-z0-9!#$%&'*+.^_`|~-]+$/ and
      prop["type"] in ["string", "integer", "boolean"]
  end

  ## Linking a person's account

  @doc """
  Starts linking the person's account at a server that acts as each person:
  `{:ok, authorize_url, pending}`, where `pending` is kept in the person's
  browser session until the authorization comes back.
  """
  def start_link(org_id, %Principal{} = principal, name) do
    Repo.with_org(org_id, fn ->
      case fetch(org_id, name) do
        {:ok, %Server{auth: "person"} = server} ->
          state = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
          {verifier, challenge} = OAuth.pkce()

          {:ok, OAuth.authorize_url(server, state, challenge),
           %{
             "state" => state,
             "verifier" => verifier,
             "org_id" => org_id,
             "server_id" => server.id,
             "principal_id" => principal.id
           }}

        {:ok, _} ->
          {:error, {:invalid, "#{name} doesn't act as each person, so there's nothing to link"}}

        e ->
          e
      end
    end)
  end

  @doc "Finishes linking, with the authorization server's answer: `{:ok, server}`."
  def finish_link(%{"org_id" => org_id} = pending, params) do
    Repo.with_org(org_id, fn ->
      with %Server{} = server <- Repo.get(Server, pending["server_id"]) || {:error, :not_found},
           %Principal{} = principal <-
             Repo.get(Principal, pending["principal_id"]) || {:error, :not_found},
           :ok <- issuer(server, params["iss"]),
           code when is_binary(code) <- params["code"] || {:error, params["error"] || "no code"},
           {:ok, tokens} <-
             OAuth.exchange(
               server,
               Authorizations.client_secret(server),
               code,
               pending["verifier"]
             ) do
        :ok = Authorizations.put(server, principal.id, tokens)
        Sessions.drop(server, {:person, principal.id})

        Audit.record!(org_id, "mcp.linked",
          principal_id: principal.id,
          subject: server,
          data: %{server: server.name}
        )

        Logger.info("linked an account at the MCP server #{server.name}",
          org_id: org_id,
          mcp_server: server.name,
          principal_id: principal.id
        )

        {:ok, server}
      else
        {:error, {:rejected, e}} -> {:error, "the authorization server refused the code: #{e}"}
        {:error, e} -> {:error, e}
      end
    end)
  end

  defp issuer(_server, nil), do: :ok

  defp issuer(server, iss),
    do:
      if(iss == server.oauth["issuer"],
        do: :ok,
        else: {:error, "the answer came from another issuer"}
      )

  @doc "Removes the caller's own authorization at the server."
  def unlink(%Scope{org: org, principal: principal}, name) do
    Repo.with_org(org.id, fn ->
      with {:ok, server} <- fetch(org.id, name) do
        if Authorizations.delete(server, principal.id) do
          Sessions.drop(server, {:person, principal.id})

          Audit.record!(org.id, "mcp.unlinked",
            principal_id: principal.id,
            subject: server,
            data: %{server: server.name}
          )
        end

        {:ok, server}
      end
    end)
  end

  ## Views

  @doc "The caller's authorization at the server, as the API shows it."
  def authorization_view(%Server{} = s, %Principal{} = p, base_url) do
    a = Authorizations.get(s, p.id)

    %{
      linked: a != nil and a.issuer == s.oauth["issuer"],
      expires_at: a && a.access_expires_at,
      link_url: link_url(s, base_url)
    }
  end

  defp link_url(%Server{auth: "person"} = s, base_url) do
    slug =
      Repo.one!(from o in Bree.Accounts.Organization, where: o.id == ^s.org_id, select: o.slug)

    "#{base_url}/mcp-servers/link/#{slug}/#{s.name}"
  end

  defp link_url(_s, _base_url), do: nil

  @doc "A server as the API shows it to `principal`."
  def view(%Server{} = s, %Principal{} = p, base_url) do
    auth = if s.auth == "person", do: authorization_view(s, p, base_url)

    %{
      id: s.id,
      name: s.name,
      description: s.description,
      url: s.url,
      auth: s.auth,
      secret: s.secret_name,
      header: s.header,
      prefix: s.prefix,
      kinds: s.kinds,
      tools_mode: s.tools_mode,
      tools_allowed: s.tools_allowed,
      protocol_version: s.protocol_version,
      tools: cached_tools(s),
      tools_fetched_at: s.tools_fetched_at,
      tools_expire_at: s.tools_expire_at,
      last_error: s.last_error,
      oauth:
        s.oauth &&
          %{
            issuer: s.oauth["issuer"],
            client_id: s.client_id,
            registered: s.oauth["registration_endpoint"] != nil
          },
      linked: auth && auth.linked,
      link_url: auth && auth.link_url,
      created_by: s.created_by_id,
      created_at: s.inserted_at
    }
  end

  defp describe(%Server{auth: "app"}, {:rpc, code, _}), do: "it answered with error #{code}"
  defp describe(_server, e), do: describe(e)

  defp describe({:rpc, code, message}), do: "it answered with error #{code}: #{message}"
  defp describe({:unauthorized, _}), do: "it refused Bree's credential (HTTP 401)"
  defp describe(:not_linked), do: "not linked"
  defp describe(e) when is_binary(e), do: e
  defp describe(e), do: inspect(e)

  defp list_timeout, do: config(:list_timeout_ms, 15_000)
  defp config(key, default), do: HTTP.config(key) || default
end
