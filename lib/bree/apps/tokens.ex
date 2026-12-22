defmodule Bree.Apps.Tokens do
  @moduledoc """
  An app's access tokens (ADR 0039): an assertion is exchanged for one that
  reaches a single conversation as a single principal, for at most 15 minutes
  and never past the credential that came with it. Only the hash is kept.
  """

  import Ecto.Query
  require Logger

  alias Bree.{
    Accounts,
    Agents,
    Apps,
    Approvals,
    Audit,
    Conversations,
    People,
    Profiles,
    Repo,
    Scope,
    Secrets
  }

  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Agents.Agent
  alias Bree.Approvals.Approval
  alias Bree.Apps.{Access, AccessToken, App, Assertion, AssertionUse, Credential, Link}
  alias Bree.Auth.Secret
  alias Bree.Conversations.{Conversation, Message}

  @ttl 900
  @clock_skew 60
  @prefix "bree_app_"

  @doc "Whether a token has the shape of an app's access token."
  def app_token?(token), do: is_binary(token) and String.starts_with?(token, @prefix)

  @doc "Exchanges an assertion for a token. The assertion works once."
  def exchange(assertion, audience) do
    with {:ok, app, claims} <- Assertion.verify(assertion, audience),
         %Organization{} = org <- Accounts.get_organization_by_slug(claims.org) || :not_on,
         {:ok, {response, new_front}} <-
           Repo.system(fn -> Repo.transact(fn -> issue(org, app.id, claims) end) end) do
      if new_front, do: Agents.Server.kick(new_front)
      {:ok, response}
    else
      :not_on -> {:error, :not_on}
      {:error, reason} -> {:error, reason}
    end
  end

  defp issue(org, app_id, claims) do
    Apps.lock_shared(app_id)

    with {:ok, app, access} <- on(org, app_id),
         :ok <- use_once(org, app, claims),
         {:ok, principal} <- acting(org, app, access, claims),
         {:ok, trial, version} <- profile(org, app, claims) do
      scope = Scope.new(org, principal)

      {conversation, new_front} =
        Conversations.for_app(scope, app.id, claims.resource, claims.audience, version, trial)

      keep_credential(conversation, app, principal, claims)
      {token, expires_in} = create(conversation, app, principal, claims)

      Audit.record!(org.id, "app.token_issued",
        principal_id: principal.id,
        user_id: principal.user_id,
        subject: conversation,
        data: %{app: app.name, resource: claims.resource, audience: claims.audience}
      )

      response = %{
        access_token: token,
        issued_token_type: "urn:ietf:params:oauth:token-type:access_token",
        token_type: "Bearer",
        expires_in: expires_in,
        conversation_id: conversation.id
      }

      {:ok, {response, new_front}}
    end
  end

  defp profile(org, app, %{version: nil, profile: name}) do
    case Profiles.choose_for_app(org.id, app, name) do
      {:ok, version} -> {:ok, nil, version}
      {:error, _} -> {:error, {:claim, :profile}}
    end
  end

  defp profile(org, app, %{version: number, profile: name}) do
    case Profiles.Trials.allowing(org.id, app, name, number) do
      {:ok, trial, version} -> {:ok, trial, version}
      {:error, _} -> {:error, {:claim, :version}}
    end
  end

  defp on(org, app_id) do
    app = Repo.get(App, app_id)
    access = Repo.get_by(Access, org_id: org.id, app_id: app_id)

    cond do
      app == nil or app.disabled_at != nil -> {:error, :disabled}
      app.org_id not in [nil, org.id] -> {:error, :not_on}
      access == nil -> {:error, :not_on}
      true -> {:ok, app, access}
    end
  end

  defp use_once(org, app, claims) do
    row = %{
      id: UUIDv7.generate(),
      org_id: org.id,
      app_id: app.id,
      jti: claims.jti,
      expires_at: DateTime.add(claims.expires_at, @clock_skew * 1_000_000, :microsecond)
    }

    case Repo.insert_all(AssertionUse, [row], on_conflict: :nothing) do
      {1, _} -> :ok
      {0, _} -> {:error, :replayed}
    end
  end

  defp acting(org, app, %Access{unattended_tools: unattended}, %{sub: nil}) do
    if unattended == [],
      do: {:error, :not_unattended},
      else: {:ok, app_principal(org, app)}
  end

  defp acting(org, app, _access, claims) do
    user = People.vouched("app:" <> app.name, claims, app.link_email_domains)

    principal =
      Repo.get_by(Principal, org_id: org.id, user_id: user.id) ||
        Repo.insert!(%Principal{
          org_id: org.id,
          kind: "human",
          handle: Accounts.unique_handle(org.id, claims.name || claims.sub),
          name: claims.name || claims.sub,
          user_id: user.id
        })

    {:ok, principal}
  end

  defp app_principal(org, app) do
    Repo.get_by(Principal, org_id: org.id, app_id: app.id) ||
      Repo.insert!(%Principal{
        org_id: org.id,
        kind: "app",
        handle: Accounts.unique_handle(org.id, app.name),
        name: app.name,
        app_id: app.id
      })
  end

  defp keep_credential(conversation, app, principal, claims) do
    sealed =
      Secrets.seal(conversation.org_id, purpose(conversation.id, app.id), claims.credential)

    now = DateTime.utc_now()
    expires_at = DateTime.add(claims.credential_expires_at, 0, :microsecond)

    Repo.insert_all(
      Credential,
      [
        %{
          id: UUIDv7.generate(),
          org_id: conversation.org_id,
          app_id: app.id,
          conversation_id: conversation.id,
          principal_id: principal.id,
          sealed: sealed,
          expires_at: expires_at,
          inserted_at: now,
          updated_at: now
        }
      ],
      on_conflict: {:replace, [:sealed, :expires_at, :updated_at]},
      conflict_target: [:conversation_id, :principal_id]
    )
  end

  defp purpose(conversation_id, app_id),
    do: Enum.join(["app_credential", conversation_id, app_id], ":")

  @doc """
  The credential the app delegated for a principal in a conversation, while it
  lasts. The app's own stops serving once anyone else has sent a message, until
  the app sends again.
  """
  def credential(org_id, app_id, conversation_id, %Principal{} = principal) do
    now = DateTime.utc_now()

    Repo.with_org(org_id, fn ->
      with %Credential{sealed: sealed} <-
             Repo.one(
               from c in Credential,
                 where:
                   c.app_id == ^app_id and c.conversation_id == ^conversation_id and
                     c.principal_id == ^principal.id and c.expires_at > ^now
             ),
           false <- superseded?(conversation_id, principal),
           {:ok, value} <- Secrets.unseal(org_id, purpose(conversation_id, app_id), sealed) do
        {:ok, value}
      else
        _ -> :error
      end
    end)
  end

  defp superseded?(conversation_id, %Principal{kind: "app", id: id}) do
    latest =
      Repo.one(
        from m in Message,
          where: m.conversation_id == ^conversation_id,
          order_by: [desc: m.inserted_at, desc: m.id],
          limit: 1,
          select: m.principal_id
      )

    latest not in [nil, id]
  end

  defp superseded?(_conversation_id, _principal), do: false

  @doc "Who delegated the newest live credential in a conversation, or nil."
  def holder(org_id, conversation_id) do
    now = DateTime.utc_now()

    Repo.with_org(org_id, fn ->
      Repo.one(
        from c in Credential,
          join: p in Principal,
          on: p.id == c.principal_id,
          where: c.conversation_id == ^conversation_id and c.expires_at > ^now,
          order_by: [desc: c.updated_at],
          limit: 1,
          select: p
      )
    end)
  end

  defp create(conversation, app, principal, claims) do
    {token, hash} = Secret.token(@prefix)
    now = DateTime.utc_now()

    expires_at =
      Enum.min([DateTime.add(now, @ttl), claims.credential_expires_at], DateTime)

    Repo.insert!(%AccessToken{
      org_id: conversation.org_id,
      app_id: app.id,
      conversation_id: conversation.id,
      principal_id: principal.id,
      token_hash: hash,
      expires_at: DateTime.add(expires_at, 0, :microsecond)
    })

    {token, DateTime.diff(expires_at, now)}
  end

  @doc "The live token, app, organization and principal behind an app's access token."
  def authenticate(token) do
    hash = Secret.hash(token)

    case Repo.system(fn -> Repo.one(live(dynamic([t], t.token_hash == ^hash))) end) do
      nil -> :error
      auth -> {:ok, auth}
    end
  end

  @doc "Whether an authenticated token is still good."
  def alive?(%{token: %AccessToken{id: id, org_id: org_id}}),
    do: Repo.with_org(org_id, fn -> Repo.exists?(live(dynamic([t], t.id == ^id))) end)

  @doc """
  Runs `fun` in a transaction while the token is still good, holding off what
  would end it. `{:error, :revoked}` once it isn't.
  """
  def while_alive(%{app: app, org: org} = auth, fun) do
    Repo.with_org(org.id, fn ->
      Repo.transact(fn ->
        Apps.lock_shared(app.id)
        if alive?(auth), do: fun.(), else: {:error, :revoked}
      end)
    end)
  end

  defp live(which) do
    now = DateTime.utc_now()

    from t in AccessToken,
      join: a in App,
      on: a.id == t.app_id,
      join: x in Access,
      on: x.app_id == t.app_id and x.org_id == t.org_id,
      join: o in Organization,
      on: o.id == t.org_id,
      join: p in Principal,
      on: p.id == t.principal_id,
      where: ^which,
      where: t.expires_at > ^now and is_nil(a.disabled_at),
      select: %{token: t, app: a, org: o, principal: p}
  end

  @doc """
  Deletes an app's tokens, credentials and links, in one organization or in
  all, ends their event streams, closes its pending approvals and stops its
  agents' work, dropping their queued messages.
  """
  def revoke(app_id, org_id \\ nil) do
    tokens = of_app(AccessToken, app_id, org_id)

    agent_ids =
      Repo.all(
        from t in tokens,
          join: a in Agent,
          on: a.conversation_id == t.conversation_id and a.kind == "front",
          distinct: true,
          select: a.id
      )

    Repo.delete_all(tokens)
    Repo.delete_all(of_app(Credential, app_id, org_id))
    Repo.delete_all(of_app(Link, app_id, org_id))
    Enum.each(agent_ids, &Agents.broadcast(&1, :app_token_revoked))
    end_approvals(app_id, org_id)
    stop_agents(app_id, org_id)
  end

  defp end_approvals(app_id, org_id) do
    pending =
      from a in Approval,
        join: c in Conversation,
        on: c.id == a.conversation_id,
        where: c.app_id == ^app_id and a.status == "pending",
        lock: "FOR UPDATE"

    pending =
      if org_id, do: where(pending, [a], a.org_id == ^org_id), else: pending

    for approval <- Repo.all(pending), do: Approvals.close!(approval, "ended")
  end

  defp stop_agents(app_id, org_id) do
    for agent <- Repo.all(of_app(Agent, app_id, org_id)), Agents.busy?(agent.id) do
      Agents.drop_queued(agent)
      Repo.after_commit(fn -> cancel_work(agent) end)
    end
  end

  defp cancel_work(agent) do
    with {:error, why} <- Agents.Server.stop(agent) do
      Logger.error("couldn't stop an app's agent: #{why}",
        org_id: agent.org_id,
        agent_id: agent.id
      )
    end
  end

  @doc "Deletes the credentials stored for an app."
  def drop_credentials(app_id), do: Repo.delete_all(of_app(Credential, app_id, nil))

  defp of_app(schema, app_id, nil), do: from(r in schema, where: r.app_id == ^app_id)

  defp of_app(schema, app_id, org_id),
    do: from(r in schema, where: r.app_id == ^app_id and r.org_id == ^org_id)

  @doc "Deletes expired credentials, tokens, used assertion ids and links."
  def sweep do
    now = DateTime.utc_now()

    Repo.system(fn ->
      for schema <- [Credential, AccessToken, AssertionUse, Link] do
        Repo.delete_all(from r in schema, where: r.expires_at <= ^now)
      end
    end)

    :ok
  end
end
