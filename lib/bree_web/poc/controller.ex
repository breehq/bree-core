defmodule BreeWeb.POC.Controller do
  @moduledoc """
  PROOF OF CONCEPT, to be deleted: a dev-only debugging page at /poc. Delete
  `lib/bree_web/poc/`, `priv/poc/` and the POC block in the router.

  The page uses the public API with a short-lived session minted for the
  browser's signed-in user, and reads the dev cluster's logs for instance
  admins.
  """
  use BreeWeb, :controller

  alias Bree.Auth.Sessions
  alias Bree.People

  def index(conn, _params) do
    conn
    |> put_resp_content_type("text/html")
    |> put_resp_header("cache-control", "no-store")
    |> send_file(200, Application.app_dir(:bree, "priv/poc/index.html"))
  end

  def token(conn, _params) do
    case BreeWeb.SignInController.current_user(conn) do
      nil ->
        conn |> put_status(401) |> json(%{error: "signed_out", sign_in: "/signin"})

      user ->
        {:ok, _session, tokens} = Sessions.create(user.id, "poc page", ~w(read write))
        json(conn, %{access_token: tokens.access_token, admin: People.instance_admin?(user)})
    end
  end

  def logs(conn, %{"q" => query} = params) do
    with user when not is_nil(user) <- BreeWeb.SignInController.current_user(conn),
         true <- People.instance_admin?(user) do
      limit = params |> Map.get("limit", "500") |> String.to_integer() |> min(5000)

      case Req.post(logs_url() <> "/select/logsql/query",
             form: [query: query, limit: limit],
             receive_timeout: 20_000,
             retry: false,
             decode_body: false
           ) do
        {:ok, %{status: 200, body: body}} ->
          conn |> put_resp_content_type("application/x-ndjson") |> send_resp(200, body)

        {:ok, %{status: status, body: body}} ->
          conn |> put_status(502) |> json(%{error: "logs", status: status, body: body})

        {:error, e} ->
          conn |> put_status(502) |> json(%{error: "logs", message: Exception.message(e)})
      end
    else
      _ -> conn |> put_status(403) |> json(%{error: "instance admins only"})
    end
  end

  defp logs_url, do: System.get_env("BREE_POC_LOGS_URL", "http://127.0.0.1:19428")
end
