defmodule BreeWeb.GitAppController do
  @moduledoc """
  Creating the install's GitHub App through GitHub's manifest flow (ADR 0017),
  started by `bree git connect github`. Only an instance admin, signed in in the
  browser, may create it, and the callback must carry the state this browser
  was given.
  """
  use BreeWeb, :controller

  alias Bree.GitProviders.GitHub.App
  alias Bree.People
  alias BreeWeb.{Pages, SignInController, URLs}

  def new(conn, %{"provider" => "github"} = params) do
    with {:ok, _user} <- admin(conn),
         nil <- App.get(),
         url when is_binary(url) <- Application.get_env(:bree, :webhook_url) || :no_webhook_url,
         base = URLs.base(conn),
         {:ok, manifest} <- App.manifest(params["name"] || "Bree", base, webhook_url(url)),
         state = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false),
         {:ok, action} <- App.new_app_url(params["owner"], state) do
      conn
      |> put_session(:git_app_state, state)
      |> Pages.render(
        :git_app_new,
        "GitHub App",
        %{
          owner: params["owner"],
          manifest: manifest,
          manifest_json: Jason.encode!(manifest),
          permissions:
            Enum.map_join(manifest.default_permissions, ", ", fn {k, v} -> "#{k}: #{v}" end),
          action: action
        },
        200,
        form_action: App.web_url()
      )
    else
      %Bree.GitApp{} ->
        exists(conn)

      :no_webhook_url ->
        error(
          conn,
          "No webhook URL",
          "Set BREE_WEBHOOK_URL to the public URL GitHub delivers webhooks to."
        )

      {:error, :invalid_name} ->
        error(
          conn,
          "Invalid name",
          "An app name is up to 34 letters, digits, spaces, dots, dashes or underscores."
        )

      {:error, :invalid_owner} ->
        error(conn, "Invalid owner", "That isn't a GitHub organization name.")

      {:error, conn} ->
        conn
    end
  end

  def new(conn, _params), do: error(conn, "Not found", "Bree doesn't know that provider.", 404)

  def created(conn, %{"provider" => "github", "code" => code, "state" => state}) do
    expected = get_session(conn, :git_app_state)
    conn = delete_session(conn, :git_app_state)

    with true <- valid_state?(expected, state) || :stale,
         {:ok, user} <- admin(conn),
         {:ok, app} <- App.complete(code, user.id) do
      Pages.render(conn, :message, "GitHub App", %{
        heading: "Created #{app.name}",
        tone: :ok,
        body: "Now install it on the repositories Bree should work in.",
        link: {"Install on GitHub", app.html_url <> "/installations/new"}
      })
    else
      :stale ->
        error(conn, "Stale link", "Start again with bree git connect github.")

      {:error, :exists} ->
        exists(conn)

      {:error, :invalid_code} ->
        error(conn, "Invalid code", "GitHub's code is malformed. Start again.")

      {:error, message} when is_binary(message) ->
        error(conn, "Couldn't create the app", message, 502)

      {:error, conn} ->
        conn
    end
  end

  def created(conn, _params), do: error(conn, "Not created", "GitHub didn't send a code.")

  defp admin(conn) do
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
             body: "Sign in as an instance admin, then run bree git connect github again.",
             link: {"Sign in", "/signin"}
           },
           401
         )}

      user ->
        if People.instance_admin?(user),
          do: {:ok, user},
          else:
            {:error,
             error(
               conn,
               "Not allowed",
               "Only an instance admin can create the install's GitHub App.",
               403
             )}
    end
  end

  defp exists(conn) do
    app = App.get()

    error(
      conn,
      "Already set up",
      "This install's GitHub App is #{app.slug}, owned by #{app.owner}.",
      409
    )
  end

  defp webhook_url(base), do: String.trim_trailing(base, "/") <> "/webhooks/github"

  defp valid_state?(expected, given) when is_binary(expected) and is_binary(given),
    do: Plug.Crypto.secure_compare(expected, given)

  defp valid_state?(_, _), do: false

  defp error(conn, heading, hint, status \\ 400),
    do:
      Pages.render(
        conn,
        :message,
        heading,
        %{heading: heading, tone: :error, body: "", hint: hint},
        status
      )
end
