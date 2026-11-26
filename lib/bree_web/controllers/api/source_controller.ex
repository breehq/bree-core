defmodule BreeWeb.Api.SourceController do
  @moduledoc """
  Source trees by content (ADR 0016): the CLI asks which blobs are missing,
  uploads only those, then records the tree. Stored per organization by
  bree-builder.
  """
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Builder
  alias BreeWeb.Api.Errors

  plug :require_scope, "write"

  @max_blob_bytes 256 * 1024 * 1024

  def missing(conn, %{"hashes" => hashes}) when is_list(hashes) do
    case Builder.missing(conn.assigns.scope.org.id, hashes) do
      {:ok, missing} -> json(conn, %{missing: missing})
      {:error, e} -> builder_error(conn, e)
    end
  end

  def missing(conn, _), do: Errors.send_error(conn, 400, "invalid", "hashes is required")

  def put_blob(conn, %{"hash" => hash}) do
    case read_all(conn, []) do
      {:ok, body, conn} ->
        case Builder.put_blob(conn.assigns.scope.org.id, hash, body) do
          :ok -> send_resp(conn, 204, "")
          {:error, e} -> builder_error(conn, e)
        end

      {:error, :too_large, conn} ->
        Errors.send_error(conn, 413, "too_large", "a file is larger than 256 MiB")
    end
  end

  def put_tree(conn, %{"entries" => entries}) when is_list(entries) do
    case Builder.put_tree(conn.assigns.scope.org.id, entries) do
      {:ok, tree} -> json(conn, %{tree: tree})
      {:error, e} -> builder_error(conn, e)
    end
  end

  def put_tree(conn, _), do: Errors.send_error(conn, 400, "invalid", "entries is required")

  def validate(conn, %{"environments" => envs}) when is_map(envs) do
    case Builder.validate(envs) do
      {:ok, result} -> json(conn, result)
      {:error, e} -> builder_error(conn, e)
    end
  end

  def validate(conn, _),
    do: Errors.send_error(conn, 400, "invalid", "environments is required: {name: definition}")

  defp read_all(conn, acc, size \\ 0) do
    case read_body(conn, length: 8 * 1024 * 1024) do
      {:ok, chunk, conn} -> finish(conn, [acc | chunk], size + byte_size(chunk), :ok)
      {:more, chunk, conn} -> finish(conn, [acc | chunk], size + byte_size(chunk), :more)
    end
  end

  defp finish(conn, _acc, size, _) when size > @max_blob_bytes, do: {:error, :too_large, conn}
  defp finish(conn, acc, _size, :ok), do: {:ok, acc, conn}
  defp finish(conn, acc, size, :more), do: read_all(conn, acc, size)

  @doc false
  def builder_error(conn, %{status: status, error: code, message: message, body: body})
      when status in 400..499 do
    conn |> put_status(status) |> json(Map.merge(body, %{"error" => code, "message" => message}))
  end

  def builder_error(conn, %{message: message}),
    do: Errors.send_error(conn, 502, "builder_unavailable", message)
end
