defmodule BreeWeb.Ext.ActionController do
  @moduledoc """
  Where extension workers call actions during a delivery or tool call
  (protocol, *Actions*): `POST /ext/v1/<action>` with the lease's token.
  """
  use BreeWeb, :controller

  alias Bree.Extensions.Actions

  def call_action(conn, %{"action" => parts}) do
    action = Enum.join(List.wrap(parts), ".")
    args = Map.drop(conn.body_params, ["action"])

    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, ctx} <- Actions.authenticate(token),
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
