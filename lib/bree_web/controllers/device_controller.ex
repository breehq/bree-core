defmodule BreeWeb.DeviceController do
  @moduledoc """
  The verification page of the device flow (ADR 0011): a person enters or
  follows the code from their terminal, signs in, checks the code and the
  device, and approves or denies.
  """
  use BreeWeb, :controller

  alias Bree.Auth.{DeviceFlow, Secret}
  alias Bree.People
  alias BreeWeb.{Pages, SignInController}

  def show(conn, %{"code" => code}) do
    conn
    |> put_session(:user_code, Secret.normalize_code(code))
    |> redirect(to: "/device")
  end

  def show(conn, _params) do
    with code when is_binary(code) <- get_session(conn, :user_code),
         {:ok, auth} <- DeviceFlow.pending(code) do
      case SignInController.current_user(conn) do
        nil -> redirect(conn, to: "/signin")
        user -> confirm(conn, auth, user)
      end
    else
      nil -> enter_code(conn, nil, "")
      {:error, :not_found} -> expired(conn)
    end
  end

  def lookup(conn, %{"code" => code}) do
    code = Secret.normalize_code(code)

    case DeviceFlow.pending(code) do
      {:ok, _} -> conn |> put_session(:user_code, code) |> redirect(to: "/device")
      {:error, :not_found} -> enter_code(conn, "That code isn't valid or has expired.", code, 404)
    end
  end

  def approve(conn, _params), do: decide(conn, &DeviceFlow.approve/2)
  def deny(conn, _params), do: decide(conn, &DeviceFlow.deny/2)

  defp decide(conn, fun) do
    with code when is_binary(code) <- get_session(conn, :user_code),
         {:ok, auth} <- DeviceFlow.pending(code),
         user when user != nil <- SignInController.current_user(conn),
         {:ok, auth} <- fun.(auth, user) do
      conn = delete_session(conn, :user_code)

      if auth.status == "approved" do
        Pages.render(conn, :message, "Signed in", %{
          heading: "You're signed in",
          tone: :ok,
          body:
            "#{auth.client_label} is signed in. You can close this tab and go back to your terminal."
        })
      else
        Pages.render(conn, :message, "Denied", %{
          heading: "Sign-in denied",
          body:
            "#{auth.client_label} was not signed in. If you didn't start this, nothing else needs doing."
        })
      end
    else
      {:error, :invalid_setup_code} ->
        Pages.render(
          conn,
          :message,
          "Setup code",
          %{
            heading: "The setup code is no longer valid",
            tone: :error,
            body: "Someone used it first, or it expired. Nothing was approved.",
            hint: "Ask the person who runs this server for a new code: mix bree.setup_code"
          },
          409
        )

      _ ->
        expired(conn)
    end
  end

  defp confirm(conn, auth, user) do
    Pages.render(conn, :confirm, "Approve sign-in", %{
      auth: auth,
      user: user,
      email: user |> People.emails() |> List.first(),
      access: describe(auth.scopes)
    })
  end

  defp describe(scopes) do
    cond do
      "setup" in scopes -> "Read, act, and set up organizations and members"
      "write" in scopes -> "Read and act: send messages, steer and cancel tasks"
      true -> "Read only"
    end
  end

  defp enter_code(conn, error, code, status \\ 200),
    do: Pages.render(conn, :enter_code, "Sign in a device", %{error: error, code: code}, status)

  defp expired(conn) do
    conn
    |> delete_session(:user_code)
    |> Pages.render(
      :message,
      "Expired",
      %{
        heading: "This sign-in has expired",
        tone: :error,
        body: "The code is no longer valid. Start again from your terminal.",
        hint: "bree auth login",
        link: {"Enter another code", "/device"}
      },
      410
    )
  end
end
