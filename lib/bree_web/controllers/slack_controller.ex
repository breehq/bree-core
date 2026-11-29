defmodule BreeWeb.SlackController do
  @moduledoc """
  The browser's part of Slack (ADR 0024): an owner installing the app in their
  workspace, and a person linking their Slack account by signing in with
  Slack. Both need the browser signed in to Bree, and each callback must carry
  the state this browser was given.
  """
  use BreeWeb, :controller
  require Logger

  alias Bree.{Organizations, Repo, Slack}
  alias Bree.Accounts
  alias BreeWeb.{Pages, SignInController, URLs}

  def install(conn, %{"org" => slug}) do
    with {:ok, user} <- signed_in(conn, "/slack/install?" <> URI.encode_query(org: slug)),
         {:ok, scope} <- owner(user, slug),
         state = random(),
         {:ok, url} <- Slack.install_url(scope, redirect_uri(conn, "installed"), state) do
      conn
      |> put_session(:slack_install, %{"state" => state, "org" => scope.org.id})
      |> redirect(external: url)
    else
      {:error, %Plug.Conn{} = conn} -> conn
      {:error, reason} -> refuse(conn, reason)
    end
  end

  def installed(conn, params) do
    pending = get_session(conn, :slack_install) || %{}
    conn = delete_session(conn, :slack_install)

    with :ok <- denied(params),
         true <- valid_state?(pending["state"], params["state"]) || {:error, :stale},
         {:ok, user} <- signed_in(conn, nil),
         %{} = org <-
           (pending["org"] && Accounts.get_organization(pending["org"])) || {:error, :stale},
         {:ok, scope} <- owner(user, org.slug),
         {:ok, connection} <-
           Repo.with_org(org.id, fn ->
             Slack.install(scope, params["code"], redirect_uri(conn, "installed"))
           end) do
      Pages.render(conn, :message, "Slack connected", %{
        heading: "Connected #{connection.team_name}",
        tone: :ok,
        body:
          "Bree is in your Slack workspace for #{org.name}. Invite her to a channel and mention her, or send her a DM."
      })
    else
      {:error, %Plug.Conn{} = conn} -> conn
      {:error, reason} -> refuse(conn, reason)
    end
  end

  def link(conn, %{"team" => team}) do
    with {:ok, _user} <- signed_in(conn, "/slack/link?" <> URI.encode_query(team: team)),
         state = random(),
         nonce = random(),
         {:ok, url} <- Slack.link_url(team, redirect_uri(conn, "linked"), state, nonce) do
      conn
      |> put_session(:slack_link, %{"state" => state, "nonce" => nonce})
      |> redirect(external: url)
    else
      {:error, %Plug.Conn{} = conn} -> conn
      {:error, reason} -> refuse(conn, reason)
    end
  end

  def link(conn, _params), do: refuse(conn, :bad_request)

  def linked(conn, params) do
    pending = get_session(conn, :slack_link) || %{}
    conn = delete_session(conn, :slack_link)

    with :ok <- denied(params),
         true <- valid_state?(pending["state"], params["state"]) || {:error, :stale},
         {:ok, user} <- signed_in(conn, nil),
         {:ok, identity, connection} <-
           Slack.link(user, params["code"], redirect_uri(conn, "linked"), pending["nonce"]) do
      member? =
        Organizations.membership(user, Accounts.get_organization(connection.org_id)) != nil

      Pages.render(conn, :message, "Slack linked", %{
        heading: "Linked #{identity.login || "your Slack account"}",
        tone: :ok,
        body:
          if(member?,
            do: "Bree knows you in #{connection.team_name} now. Send your message again.",
            else:
              "Linked, but you aren't a member of the organization #{connection.team_name} is connected to. Ask one of its owners to invite you."
          )
      })
    else
      {:error, %Plug.Conn{} = conn} -> conn
      {:error, reason} -> refuse(conn, reason)
    end
  end

  defp denied(%{"error" => e}), do: {:error, {:denied, e}}
  defp denied(%{"code" => code}) when is_binary(code), do: :ok
  defp denied(_), do: {:error, :bad_request}

  defp owner(user, slug) do
    case Organizations.scope_for(user, slug) do
      {:ok, %{principal: %{role: "owner"}} = scope} -> {:ok, scope}
      {:ok, _} -> {:error, :not_an_owner}
      {:error, _} -> {:error, :not_a_member}
    end
  end

  defp signed_in(conn, return_to) do
    case SignInController.current_user(conn) do
      nil when is_binary(return_to) -> {:error, SignInController.sign_in_then(conn, return_to)}
      nil -> {:error, :signed_out}
      user -> {:ok, user}
    end
  end

  defp redirect_uri(conn, step), do: URLs.base(conn) <> "/slack/" <> step

  defp random, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  defp valid_state?(expected, given) when is_binary(expected) and is_binary(given),
    do: Plug.Crypto.secure_compare(expected, given)

  defp valid_state?(_, _), do: false

  defp refuse(conn, reason) do
    {status, heading, hint} = describe(reason)
    Logger.info("slack browser flow refused: #{inspect(reason)}")

    Pages.render(
      conn,
      :message,
      heading,
      %{heading: heading, tone: :error, body: "", hint: hint},
      status
    )
  end

  defp describe(:no_app),
    do:
      {409, "No Slack app",
       "This install has no Slack app yet: an instance admin runs bree slack app create."}

  defp describe(:not_an_owner),
    do: {403, "Owners only", "Only an owner of the organization can connect Slack."}

  defp describe(:not_a_member),
    do: {403, "Not a member", "You aren't a member of that organization."}

  defp describe(:stale),
    do: {400, "Stale link", "Start again: the link you followed has expired or was used already."}

  defp describe(:signed_out),
    do: {401, "Sign in first", "Sign in to Bree in this browser, then start again."}

  defp describe(:bad_request), do: {400, "Bad request", "That link is incomplete."}

  defp describe(:connected_elsewhere),
    do: {409, "Already connected", "That Slack workspace is connected to another organization."}

  defp describe(:enterprise_install),
    do:
      {400, "Not supported",
       "Install Bree in a single workspace, not across an Enterprise Grid organization."}

  defp describe(:not_connected),
    do:
      {409, "Workspace not connected",
       "That Slack workspace isn't connected to any organization in Bree."}

  defp describe(:linked_to_someone_else),
    do: {409, "Already linked", "That Slack account is linked to another person here."}

  defp describe(:other_account_linked),
    do:
      {409, "Another account is linked",
       "You've already linked a different account in that workspace."}

  defp describe({:denied, e}), do: {400, "Cancelled", "Slack said: #{e}."}
  defp describe(message) when is_binary(message), do: {502, "Slack refused", message}
end
