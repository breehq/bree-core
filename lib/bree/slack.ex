defmodule Bree.Slack do
  @moduledoc """
  Slack (ADR 0024): the install's one Slack app, the workspaces organizations
  connect, and who a Slack user is in Bree. A workspace belongs to one
  organization; a Slack user is a member only through an identity they linked
  themselves by signing in with Slack, never by a matching email.
  """
  import Ecto.Query
  require Logger

  alias Bree.{Audit, InstanceSecrets, People, Repo, Scope}
  alias Bree.Accounts.Principal
  alias Bree.People.{Identity, User}
  alias Bree.Secrets.Keyring
  alias Bree.Slack.{API, App, Connection}

  @bot_scopes ~w(app_mentions:read channels:history groups:history im:history mpim:history
                 chat:write reactions:write users:read channels:read groups:read)
  @bot_events ~w(app_mention message.channels message.groups message.im message.mpim
                 app_uninstalled tokens_revoked user_change)

  ## The app

  @doc "The install's Slack app, or nil."
  def app, do: Repo.system(fn -> Repo.one(App) end)

  def signing_secret, do: InstanceSecrets.reveal("slack.signing_secret")

  @doc """
  The app's manifest. `base` is where browsers reach this server; `webhooks`
  is the public URL of the webhook listener.
  """
  def manifest(name, base, webhooks) do
    %{
      display_information: %{
        name: name,
        description: "Your team's teammate. Mention Bree to get things done.",
        background_color: "#2c2d30"
      },
      features: %{
        bot_user: %{display_name: name, always_online: true},
        app_home: %{
          home_tab_enabled: false,
          messages_tab_enabled: true,
          messages_tab_read_only_enabled: false
        }
      },
      oauth_config: %{
        redirect_urls: [base <> "/slack"],
        scopes: %{bot: @bot_scopes}
      },
      settings: %{
        event_subscriptions: %{
          request_url: webhooks <> "/webhooks/slack/events",
          bot_events: @bot_events
        },
        interactivity: %{
          is_enabled: true,
          request_url: webhooks <> "/webhooks/slack/interactions"
        },
        org_deploy_enabled: false,
        socket_mode_enabled: false,
        token_rotation_enabled: true
      }
    }
  end

  @doc """
  Creates the install's app from its manifest, with an app configuration token
  an instance admin generated at Slack. The token is used once and not kept.
  """
  def create_app(%User{} = user, config_token, name, base, webhooks) do
    manifest = manifest(name, base, webhooks)

    # Slack checks the events URL as it saves a manifest, so it's added once the signing secret is kept.
    first = update_in(manifest, [:settings], &Map.delete(&1, :event_subscriptions))

    cond do
      not People.instance_admin?(user) ->
        {:error, :not_an_admin}

      app() != nil ->
        {:error, :exists}

      true ->
        case API.call(config_token, "apps.manifest.create", %{manifest: first}) do
          {:ok, %{"app_id" => app_id, "credentials" => creds}} ->
            InstanceSecrets.put("slack.client_secret", creds["client_secret"], user.id)
            InstanceSecrets.put("slack.signing_secret", creds["signing_secret"], user.id)

            app =
              Repo.system(fn ->
                Repo.insert!(%App{
                  app_id: app_id,
                  client_id: creds["client_id"],
                  name: name,
                  created_by_id: user.id
                })
              end)

            Repo.system(fn ->
              Audit.record!(nil, "slack.app_created",
                user_id: user.id,
                subject: app,
                data: %{app_id: app_id}
              )
            end)

            Logger.info("slack app #{app_id} created", app_id: app_id)
            {:ok, app, subscribe_events(config_token, app_id, manifest)}

          {:error, {:rate_limited, _}} ->
            {:error, "Slack is rate-limiting; try again in a minute"}

          {:error, "invalid_manifest"} ->
            {:error, "Slack refused the manifest"}

          {:error, e} ->
            {:error, "Slack refused: #{e}"}
        end
    end
  end

  defp subscribe_events(config_token, app_id, manifest) do
    case API.call(config_token, "apps.manifest.update", %{app_id: app_id, manifest: manifest}) do
      {:ok, _} ->
        :verified

      {:error, e} ->
        Logger.warning("slack app #{app_id}: events URL not verified: #{inspect(e)}",
          app_id: app_id
        )

        {:unverified, if(is_binary(e), do: e, else: inspect(e))}
    end
  end

  @doc """
  Brings the install's app at Slack up to date with Bree's manifest: its
  scopes, events and URLs. With an app configuration token an instance admin
  generated at Slack, used once and not kept. Workspaces approve new scopes
  when an owner connects again.
  """
  def update_app(%User{} = user, config_token, base, webhooks) do
    with true <- People.instance_admin?(user) || {:error, :not_an_admin},
         %App{} = app <- app() || {:error, :no_app} do
      manifest = manifest(app.name, base, webhooks)

      case API.call(config_token, "apps.manifest.update", %{
             app_id: app.app_id,
             manifest: manifest
           }) do
        {:ok, _} ->
          Repo.system(fn ->
            Audit.record!(nil, "slack.app_updated",
              user_id: user.id,
              subject: app,
              data: %{app_id: app.app_id, scopes: @bot_scopes}
            )
          end)

          Logger.info("slack app #{app.app_id} updated", app_id: app.app_id)
          {:ok, app}

        {:error, {:rate_limited, _}} ->
          {:error, "Slack is rate-limiting; try again in a minute"}

        {:error, e} ->
          {:error, "Slack refused: #{e}"}
      end
    end
  end

  @doc "The scopes Bree's bot asks a workspace for."
  def bot_scopes, do: @bot_scopes

  ## Connecting a workspace

  @doc "Where an owner installs the app in their workspace."
  def install_url(%Scope{principal: %{role: "owner"}}, redirect_uri, state) do
    case app() do
      nil ->
        {:error, :no_app}

      app ->
        {:ok,
         "https://slack.com/oauth/v2/authorize?" <>
           URI.encode_query(%{
             client_id: app.client_id,
             scope: Enum.join(@bot_scopes, ","),
             redirect_uri: redirect_uri,
             state: state
           })}
    end
  end

  def install_url(_scope, _redirect_uri, _state), do: {:error, :not_an_owner}

  @doc """
  Finishes an install: exchanges Slack's code for the bot token and connects
  the workspace, which must not belong to another organization.
  """
  def install(%Scope{org: org, principal: %{role: "owner"} = principal}, code, redirect_uri) do
    with %App{} = app <- app() || {:error, :no_app},
         {:ok, secret} <- InstanceSecrets.reveal("slack.client_secret"),
         {:ok, grant} <-
           API.call(nil, "oauth.v2.access", %{code: code, redirect_uri: redirect_uri},
             basic: {app.client_id, secret}
           ),
         :ok <- workspace_install(grant),
         team_id = grant["team"]["id"],
         :ok <- free(team_id, org.id) do
      now = DateTime.utc_now()

      fields = %{
        team_name: grant["team"]["name"],
        app_id: grant["app_id"],
        bot_user_id: grant["bot_user_id"],
        status: "active",
        installed_by_id: principal.id,
        updated_at: now
      }

      {:ok, connection} =
        Repo.transact(fn ->
          connection =
            case Repo.get_by(Connection, team_id: team_id) do
              nil ->
                Repo.insert!(
                  struct(
                    Connection,
                    Map.merge(fields, %{
                      org_id: org.id,
                      team_id: team_id,
                      keyring: Keyring.impl().id(),
                      bot_token: <<>>
                    })
                  )
                )

              existing ->
                existing |> Ecto.Changeset.change(fields) |> Repo.update!()
            end

          {:ok, put_tokens!(connection, grant)}
        end)

      Audit.record!(org.id, "slack.connected",
        principal_id: principal.id,
        subject: connection,
        data: %{team_id: team_id, team: connection.team_name}
      )

      Logger.info("slack workspace #{team_id} connected", org_id: org.id, team_id: team_id)
      {:ok, connection}
    else
      {:error, {:rate_limited, _}} -> {:error, "Slack is rate-limiting; try again in a minute"}
      {:error, :not_found} -> {:error, :no_app}
      {:error, e} -> {:error, e}
    end
  end

  def install(_scope, _code, _redirect_uri), do: {:error, :not_an_owner}

  # Org-wide (Enterprise Grid) installs aren't supported.
  defp workspace_install(%{"is_enterprise_install" => true}), do: {:error, :enterprise_install}
  defp workspace_install(%{"team" => %{"id" => id}}) when is_binary(id), do: :ok
  defp workspace_install(_), do: {:error, "Slack's answer named no workspace"}

  defp free(team_id, org_id) do
    case Repo.system(fn -> Repo.get_by(Connection, team_id: team_id) end) do
      %Connection{org_id: ^org_id} -> :ok
      %Connection{} -> {:error, :connected_elsewhere}
      nil -> :ok
    end
  end

  def connections(%Scope{org: org}),
    do: Repo.all(from c in Connection, where: c.org_id == ^org.id, order_by: c.inserted_at)

  @doc """
  Sends `text` to a person in the organization's Slack workspace as a direct
  message from Bree. `who` is their member id (`U…`) or `@name`. Only for
  delivering what an owner chose to send: it says nothing about who they are.
  """
  def direct_message(%Scope{} = scope, who, text) when is_binary(who) do
    with {:ok, connection} <- only_connection(scope),
         {:ok, token} <- bot_token(connection),
         {:ok, user_id} <- slack_user(token, String.trim(who), connection.team_name),
         {:ok, _} <- API.call(token, "chat.postMessage", %{channel: user_id, text: text}) do
      {:ok, %{team_id: connection.team_id, user: user_id}}
    else
      {:error, {:rate_limited, s}} -> {:error, "Slack is rate limiting Bree; try again in #{s}s"}
      {:error, message} when is_binary(message) -> {:error, message}
    end
  end

  @doc "The organization's one active workspace, or why there isn't one."
  def only_connection(scope) do
    case Enum.filter(connections(scope), &(&1.status == "active")) do
      [connection] -> {:ok, connection}
      [] -> {:error, "the organization has no Slack workspace connected: bree slack connect"}
      _ -> {:error, "the organization has several Slack workspaces; share the link instead"}
    end
  end

  defp slack_user(_token, "U" <> _ = id, _team) do
    if id =~ ~r/^U[A-Z0-9]{2,}$/, do: {:ok, id}, else: {:error, "#{id} isn't a Slack member id"}
  end

  defp slack_user(token, "@" <> name, team),
    do: find_user(token, String.downcase(name), team, nil)

  defp slack_user(_token, who, _team),
    do: {:error, "name them as @name or by member id, not #{who}"}

  defp find_user(token, name, team, cursor) do
    with {:ok, body} <- API.call(token, "users.list", %{limit: 200, cursor: cursor}) do
      matches =
        for u <- body["members"] || [],
            u["deleted"] != true and u["is_bot"] != true and u["id"] != "USLACKBOT",
            name in Enum.map(
              [u["name"], get_in(u, ["profile", "display_name"])],
              &String.downcase(&1 || "")
            ),
            do: u["id"]

      next = get_in(body, ["response_metadata", "next_cursor"])

      case matches do
        [id] -> {:ok, id}
        [_ | _] -> {:error, "several people in #{team} go by @#{name}; use their member id"}
        [] when next not in [nil, ""] -> find_user(token, name, team, next)
        [] -> {:error, "nobody in #{team} goes by @#{name}"}
      end
    end
  end

  @doc "Disconnects a workspace: revokes the bot token at Slack and forgets it."
  def disconnect(%Scope{org: org, principal: %{role: "owner"} = principal}, team_id) do
    case Repo.get_by(Connection, org_id: org.id, team_id: team_id) do
      nil ->
        {:error, :not_found}

      connection ->
        with {:ok, token} <- bot_token(connection) do
          case API.call(token, "auth.revoke", %{}) do
            {:ok, _} -> :ok
            {:error, e} -> Logger.warning("revoking the slack token failed: #{inspect(e)}")
          end
        end

        Repo.delete!(connection)

        Audit.record!(org.id, "slack.disconnected",
          principal_id: principal.id,
          subject: connection,
          data: %{team_id: team_id}
        )

        {:ok, connection}
    end
  end

  def disconnect(_scope, _team_id), do: {:error, :not_an_owner}

  @doc "The active connection for a workspace, in any organization. Only for routing Slack's events."
  def connection_for_team(team_id) when is_binary(team_id) do
    Repo.system(fn -> Repo.get_by(Connection, team_id: team_id, status: "active") end)
  end

  def connection_for_team(_), do: nil

  @doc "Slack says the app is gone from the workspace, or its tokens were revoked."
  def revoked(%Connection{} = connection, why) do
    connection = connection |> Ecto.Changeset.change(status: "revoked") |> Repo.update!()

    Audit.record!(connection.org_id, "slack.revoked",
      subject: connection,
      data: %{team_id: connection.team_id, why: why}
    )

    Logger.warning("slack workspace #{connection.team_id} revoked: #{why}",
      org_id: connection.org_id,
      team_id: connection.team_id
    )

    connection
  end

  ## The bot token

  @doc "A usable bot token for the connection, refreshed when it's about to expire."
  def bot_token(%Connection{} = connection) do
    soon = DateTime.add(DateTime.utc_now(), 300)

    cond do
      connection.status != "active" ->
        {:error, "the Slack workspace was disconnected"}

      connection.keyring != Keyring.impl().id() ->
        {:error, "the Slack token is sealed by another keyring"}

      connection.bot_token_expires_at && DateTime.before?(connection.bot_token_expires_at, soon) ->
        refresh(connection)

      true ->
        open(connection, "bot", connection.bot_token)
    end
  end

  # Slack rotates the refresh token on every refresh, so callers holding an older
  # copy of the connection must not refresh with it: the row is re-read under a lock.
  defp refresh(connection) do
    with %App{} = app <- app() || {:error, "the install has no Slack app"},
         {:ok, secret} <- InstanceSecrets.reveal("slack.client_secret") do
      refresh(connection, {app.client_id, secret})
    end
  end

  defp refresh(connection, client) do
    Repo.transact(fn ->
      current =
        Repo.one!(from c in Connection, where: c.id == ^connection.id, lock: "FOR UPDATE")

      soon = DateTime.add(DateTime.utc_now(), 300)

      cond do
        current.status != "active" ->
          {:error, "the Slack workspace was disconnected"}

        current.bot_token_expires_at && DateTime.before?(current.bot_token_expires_at, soon) ->
          rotate(current, client)

        true ->
          open(current, "bot", current.bot_token)
      end
    end)
    |> case do
      {:error, :refused} ->
        revoked(connection, "its refresh token was refused")
        {:error, "the Slack workspace's token was revoked"}

      result ->
        result
    end
  end

  defp rotate(connection, client) do
    with {:ok, refresh} <- open(connection, "refresh", connection.refresh_token),
         {:ok, grant} <-
           API.call(
             nil,
             "oauth.v2.access",
             %{grant_type: "refresh_token", refresh_token: refresh},
             basic: client
           ) do
      connection = put_tokens!(connection, grant)
      open(connection, "bot", connection.bot_token)
    else
      {:error, "invalid_refresh_token"} ->
        {:error, :refused}

      {:error, e} ->
        {:error, e}
    end
  end

  defp put_tokens!(connection, grant) do
    keyring = Keyring.impl()
    seal = fn kind, v -> v && keyring.wrap(v, aad(connection.team_id, kind)) end

    expires =
      case grant["expires_in"] do
        n when is_integer(n) -> DateTime.add(DateTime.utc_now(), n)
        _ -> nil
      end

    connection
    |> Ecto.Changeset.change(
      keyring: keyring.id(),
      bot_token: seal.("bot", grant["access_token"]),
      bot_token_expires_at: expires,
      refresh_token: seal.("refresh", grant["refresh_token"])
    )
    |> Repo.update!()
  end

  defp open(_connection, _kind, nil), do: {:error, "the Slack workspace has no token"}

  defp open(connection, kind, sealed) do
    case Keyring.impl().unwrap(sealed, aad(connection.team_id, kind)) do
      {:ok, token} -> {:ok, token}
      :error -> {:error, "the Slack token can't be opened"}
    end
  end

  defp aad(team_id, kind), do: "bree.slack_token:" <> team_id <> ":" <> kind

  ## People

  @doc "The identity provider for a workspace's users: `slack:<team id>`."
  def identity_provider(team_id), do: "slack:" <> team_id

  @doc """
  Who a Slack user is in the connection's organization: `{:ok, principal}`,
  `:unlinked` when they haven't linked their Slack account, or `:not_member`
  when they have but aren't a member.
  """
  def principal_for(%Connection{} = connection, slack_user) when is_binary(slack_user) do
    provider = identity_provider(connection.team_id)

    Repo.system(fn ->
      case Repo.get_by(Identity, provider: provider, subject: slack_user) do
        nil ->
          :unlinked

        identity ->
          case Repo.get_by(Principal, org_id: connection.org_id, user_id: identity.user_id) do
            %Principal{role: role} = principal when role != nil -> {:ok, principal}
            _ -> :not_member
          end
      end
    end)
  end

  def principal_for(_connection, _), do: :unlinked

  @doc "The Slack user a principal linked in the connection's workspace, or nil."
  def linked_user(%Connection{} = connection, %Principal{user_id: user_id})
      when is_binary(user_id) do
    provider = identity_provider(connection.team_id)

    Repo.system(fn ->
      Repo.one(
        from i in Identity,
          where: i.provider == ^provider and i.user_id == ^user_id,
          select: i.subject,
          limit: 1
      )
    end)
  end

  def linked_user(_connection, _principal), do: nil

  @doc "Where Sign in with Slack starts, to link a person's Slack account."
  def link_url(team_id, redirect_uri, state, nonce) do
    case app() do
      nil ->
        {:error, :no_app}

      app ->
        {:ok,
         "https://slack.com/openid/connect/authorize?" <>
           URI.encode_query(%{
             response_type: "code",
             scope: "openid profile",
             client_id: app.client_id,
             redirect_uri: redirect_uri,
             state: state,
             nonce: nonce,
             team: team_id
           })}
    end
  end

  @doc """
  Finishes linking: Slack says who the person is through Sign in with Slack,
  and that identity is linked to the signed-in user. The workspace must be
  connected to an organization.
  """
  def link(%User{} = user, code, redirect_uri, nonce) do
    with %App{} = app <- app() || {:error, :no_app},
         {:ok, secret} <- InstanceSecrets.reveal("slack.client_secret"),
         {:ok, %{"id_token" => jwt}} <-
           API.call(nil, "openid.connect.token", %{code: code, redirect_uri: redirect_uri},
             basic: {app.client_id, secret}
           ),
         {:ok, claims} <- claims(jwt, app.client_id, nonce),
         team_id = claims["https://slack.com/team_id"],
         slack_user = claims["https://slack.com/user_id"],
         %Connection{} = connection <- connection_for_team(team_id) || {:error, :not_connected},
         {:ok, identity} <-
           People.link_identity(user.id, %{
             provider: identity_provider(team_id),
             subject: slack_user,
             login: claims["name"]
           }) do
      Repo.system(fn ->
        Audit.record!(nil, "identity.linked",
          user_id: user.id,
          subject: identity,
          data: %{provider: identity.provider}
        )
      end)

      Logger.info("slack user linked", team_id: team_id, org_id: connection.org_id)
      {:ok, identity, connection}
    else
      {:error, {:rate_limited, _}} -> {:error, "Slack is rate-limiting; try again in a minute"}
      {:error, :not_found} -> {:error, :no_app}
      {:error, e} -> {:error, e}
    end
  end

  # The ID token comes straight from Slack's token endpoint over TLS, so its claims are Slack's.
  defp claims(jwt, client_id, nonce) do
    with [_, payload, _] <- String.split(jwt, "."),
         {:ok, json} <- Base.url_decode64(payload, padding: false),
         {:ok, %{"aud" => ^client_id, "nonce" => ^nonce} = claims} <- Jason.decode(json) do
      {:ok, claims}
    else
      _ -> {:error, "Slack's sign-in answer didn't match this request"}
    end
  end

  @doc "Forgets a Slack user's link when Slack says they were deactivated."
  def deactivated(%Connection{} = connection, slack_user) do
    provider = identity_provider(connection.team_id)

    Repo.system(fn ->
      case Repo.get_by(Identity, provider: provider, subject: slack_user) do
        nil ->
          :ok

        identity ->
          Repo.delete!(identity)

          Audit.record!(nil, "identity.unlinked",
            user_id: identity.user_id,
            subject: identity,
            data: %{provider: provider, why: "deactivated in Slack"}
          )
      end
    end)
  end
end
