defmodule BreeWeb.GitLinkController do
  @moduledoc """
  Linking a signed-in person's git provider account (ADR 0017), started by
  `bree auth link <provider>`. The provider says who they are there, and Bree
  keeps the tokens that act as them.
  """
  use BreeWeb, :controller

  alias Bree.{Git, GitProvider}
  alias BreeWeb.{Pages, SignInController, URLs}

  def start(conn, %{"provider" => id}) do
    with {:ok, provider} <- provider(id),
         {:ok, _user} <- signed_in(conn),
         state = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false),
         {:ok, url} <- provider.link_url(state, callback_url(conn, id)) do
      conn |> put_session(:link_state, state) |> redirect(external: url)
    else
      {:error, :not_configured} ->
        page(conn, "Not set up", "This install has no app at that provider yet.", 409)

      {:error, %Plug.Conn{} = conn} ->
        conn

      :not_found ->
        page(conn, "Not found", "Bree doesn't know that provider.", 404)
    end
  end

  def callback(conn, %{"provider" => id} = params) do
    expected = get_session(conn, :link_state)
    conn = delete_session(conn, :link_state)

    with {:ok, provider} <- provider(id),
         true <- valid_state?(expected, params["state"]) || :stale,
         {:ok, user} <- signed_in(conn),
         {:ok, info, tokens} <- provider.link(params, callback_url(conn, id)),
         {:ok, identity} <- Git.link(user.id, provider, info, tokens) do
      Pages.render(conn, :message, "Linked", %{
        heading: "Linked #{identity.login}",
        tone: :ok,
        body: "Bree can now act as you there, for work you ask her to do."
      })
    else
      :not_found ->
        page(conn, "Not found", "Bree doesn't know that provider.", 404)

      :stale ->
        page(conn, "Stale link", "Start again with bree auth link #{id}.")

      {:error, %Plug.Conn{} = conn} ->
        conn

      {:error, :linked_to_someone_else} ->
        page(conn, "Already linked", "That account is linked to another person here.", 409)

      {:error, :other_account_linked} ->
        page(
          conn,
          "Another account is linked",
          "You've already linked a different account at that provider.",
          409
        )

      {:error, message} when is_binary(message) ->
        page(conn, "Couldn't link", message, 502)
    end
  end

  defp provider(id) do
    case GitProvider.get(id) do
      nil -> :not_found
      p -> {:ok, p}
    end
  end

  defp signed_in(conn) do
    case SignInController.current_user(conn) do
      nil ->
        {:error,
         Pages.render(
           conn,
           :message,
           "Sign in",
           %{
             heading: "Sign in first",
             tone: :error,
             body: "Sign in, then run bree auth link again.",
             link: {"Sign in", "/signin"}
           },
           401
         )}

      user ->
        {:ok, user}
    end
  end

  defp callback_url(conn, id), do: URLs.base(conn) <> "/link/#{id}/callback"

  defp valid_state?(expected, given) when is_binary(expected) and is_binary(given),
    do: Plug.Crypto.secure_compare(expected, given)

  defp valid_state?(_, _), do: false

  defp page(conn, heading, hint, status \\ 400),
    do:
      Pages.render(
        conn,
        :message,
        heading,
        %{heading: heading, tone: :error, body: "", hint: hint},
        status
      )
end
