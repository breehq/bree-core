defmodule BreeWeb.Ext.ActionController do
  @moduledoc """
  Where extension workers call actions during a delivery or tool call
  (protocol, *Actions*): `POST /ext/v1/<action>` with the lease's token in
  `bree-token`. A worker Bree runs must also be the sandbox the delivery went
  to: its egress gateway puts the sandbox's actor JWT in `Authorization`.
  """
  use BreeWeb, :controller

  require Logger
  alias Bree.Extensions.{Actions, Hosting}

  def call_action(conn, %{"action" => parts}) do
    action = Enum.join(List.wrap(parts), ".")
    args = Map.drop(conn.body_params, ["action"])

    with [token] <- get_req_header(conn, "bree-token"),
         {:ok, ctx} <- Actions.authenticate(token),
         :ok <- from_worker(conn, ctx),
         {:ok, seq} <- seq(conn) do
      case Actions.call(ctx, action, args, seq) do
        {:ok, result} ->
          json(conn, %{ok: true, result: result})

        {:error, code, message} ->
          json(conn, %{ok: false, error: %{code: code, message: message}})

        {:error, code, message, extra} ->
          json(conn, %{
            ok: false,
            error: Map.merge(extra, %{"code" => code, "message" => message})
          })
      end
    else
      {:error, :stale} ->
        json(conn, %{
          ok: false,
          error: %{code: "stale", message: "the delivery's lease isn't current; stop"}
        })

      {:error, :not_the_worker} ->
        conn
        |> put_status(403)
        |> json(%{
          ok: false,
          error: %{code: "denied", message: "calls must come from the extension's worker"}
        })

      {:error, :bad_seq} ->
        conn
        |> put_status(400)
        |> json(%{
          ok: false,
          error: %{code: "invalid", message: "bree-call-seq is a positive integer"}
        })

      _ ->
        conn
        |> put_status(401)
        |> json(%{ok: false, error: %{code: "stale", message: "a delivery token is required"}})
    end
  end

  defp from_worker(_conn, %{version: %{origin: origin}}) when origin != "build", do: :ok

  defp from_worker(conn, ctx) do
    org = Bree.Repo.get!(Bree.Accounts.Organization, ctx.org_id)

    with ["Bearer " <> jwt] <- get_req_header(conn, "authorization"),
         {:ok, identity} <- Bree.SandboxAuth.verify(jwt),
         true <-
           Hosting.worker_of?(
             ctx.extension,
             ctx.delivery && ctx.delivery.version_id,
             org,
             identity
           ) do
      :ok
    else
      other ->
        Logger.warning("an extension call didn't come from its worker: #{inspect(reason(other))}",
          org_id: ctx.org_id,
          extension: ctx.extension.name,
          delivery: ctx.delivery_id
        )

        {:error, :not_the_worker}
    end
  end

  defp reason({:error, r}), do: r
  defp reason(false), do: :another_sandbox
  defp reason(_), do: :no_sandbox_token

  defp seq(conn) do
    case get_req_header(conn, "bree-call-seq") do
      [] ->
        {:ok, nil}

      [v | _] ->
        case Integer.parse(v) do
          {n, ""} when n > 0 -> {:ok, n}
          _ -> {:error, :bad_seq}
        end
    end
  end
end
