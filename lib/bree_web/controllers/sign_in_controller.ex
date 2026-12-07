defmodule BreeWeb.SignInController do
  @moduledoc """
  Browser sign-in through a provider (ADR 0011). The browser session holds only
  the user's id, and lasts long enough to approve devices.
  """
  use BreeWeb, :controller

  alias Bree.Auth.{DeviceFlow, Provider}
  alias Bree.People
  alias BreeWeb.{Pages, URLs}

  def current_user(conn) do
    case get_session(conn, :user_id) do
      nil -> nil
      id -> People.get_user(id)
    end
  end

  def new(conn, _params) do
    providers = Provider.enabled()

    Pages.render(conn, :sign_in, "Sign in", %{
      providers: providers,
      device: pending_device(conn) && pending_device(conn).client_label,
      create_github_app:
        not Enum.any?(providers, &(&1.id() == "github")) and
          BreeWeb.GitAppController.setting_up?(conn),
      error: nil
    })
  end

  def start(conn, %{"provider" => id}) do
    case Provider.find(id) do
      nil ->
        not_found(conn)

      provider ->
        state = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

        conn
        |> put_session(:oauth_state, state)
        |> redirect(
          external: absolute(conn, provider.authorize_url(state, callback_url(conn, id)))
        )
    end
  end

  def dev_form(conn, %{"state" => state}) do
    case Provider.find("dev") do
      nil -> not_found(conn)
      _ -> Pages.render(conn, :dev_sign_in, "Dev sign-in", %{state: state})
    end
  end

  def callback(conn, %{"provider" => id} = params) do
    expected = get_session(conn, :oauth_state)
    conn = delete_session(conn, :oauth_state)

    with provider when provider != nil <- Provider.find(id),
         true <-
           valid_state?(expected, params["state"]) ||
             {:error, "The sign-in link is stale. Try again."},
         {:ok, info} <- provider.identity(params, callback_url(conn, id)),
         {:ok, user, _} <- People.sign_in(info, setup_code_id: setup_code_id(conn)) do
      next = next_page(conn)

      conn
      |> configure_session(renew: true)
      |> delete_session(:return_to)
      |> put_session(:user_id, user.id)
      |> redirect(to: next)
    else
      nil ->
        not_found(conn)

      {:error, :not_invited} ->
        cond do
          Bree.Auth.SetupCodes.needed?() ->
            refuse(conn, "This install isn't set up yet", setup_hint())

          String.starts_with?(get_session(conn, :return_to) || "", "/invite/") ->
            refuse(
              conn,
              "That account isn't the invited one",
              "Sign in with the GitHub account that has verified the email the invitation was sent to, then open the link again."
            )

          true ->
            refuse(conn, "You need an invitation", invite_hint())
        end

      {:error, :email_taken} ->
        refuse(conn, "That email belongs to another account", "Sign in the way you did before.")

      {:error, :no_verified_email} ->
        refuse(
          conn,
          "No verified email",
          "Verify an email address with your provider, then try again."
        )

      {:error, message} when is_binary(message) ->
        refuse(conn, "Sign-in failed", message)
    end
  end

  # Where a page that needed sign-in sent the browser, else where a device code waits.
  defp next_page(conn) do
    cond do
      get_session(conn, :user_code) -> "/device"
      path = get_session(conn, :return_to) -> path
      true -> "/signin/done"
    end
  end

  @doc "Sends the browser to sign in, and back to `path` (on this server) afterwards."
  def sign_in_then(conn, "/" <> rest = path) when binary_part(rest, 0, 1) != "/" do
    conn |> put_session(:return_to, path) |> redirect(to: "/signin")
  end

  def done(conn, _params) do
    case current_user(conn) do
      nil ->
        redirect(conn, to: "/signin")

      user ->
        Pages.render(conn, :message, "Signed in", %{
          heading: "Signed in as #{user.name}",
          tone: :ok,
          body: "To sign in your terminal, run bree auth login there."
        })
    end
  end

  # Signing out keeps a device code being approved, so someone else can sign in and approve it.
  def delete(conn, _params) do
    code = get_session(conn, :user_code)

    conn
    |> clear_session()
    |> configure_session(renew: true)
    |> then(&if(code, do: put_session(&1, :user_code, code), else: &1))
    |> redirect(to: "/signin")
  end

  defp setup_hint,
    do:
      "If you're setting it up and your sign-up link expired, run bree auth signup --setup-code <code> again " <>
        "for a new one: the setup code works until it's used."

  defp invite_hint,
    do:
      "This Bree is invite-only. Ask an owner to run: bree invites create --email <your email>. " <>
        "Then sign in again with an account that has verified that email."

  defp refuse(conn, heading, hint) do
    Pages.render(
      conn,
      :message,
      "Sign-in",
      %{
        heading: heading,
        tone: :error,
        body: "You weren't signed in.",
        hint: hint,
        link: {"Try again", "/signin"}
      },
      403
    )
  end

  defp valid_state?(expected, given) when is_binary(expected) and is_binary(given),
    do: Plug.Crypto.secure_compare(expected, given)

  defp valid_state?(_, _), do: false

  defp pending_device(conn) do
    with code when is_binary(code) <- get_session(conn, :user_code),
         {:ok, auth} <- DeviceFlow.pending(code) do
      auth
    else
      _ -> nil
    end
  end

  defp setup_code_id(conn), do: (auth = pending_device(conn)) && auth.setup_code_id

  defp callback_url(conn, id), do: URLs.base(conn) <> "/auth/#{id}/callback"

  defp absolute(conn, "/" <> _ = path), do: URLs.base(conn) <> path
  defp absolute(_conn, url), do: url

  defp not_found(conn),
    do:
      Pages.render(
        conn,
        :message,
        "Not found",
        %{heading: "Not found", tone: :error, body: "There's nothing here."},
        404
      )
end
