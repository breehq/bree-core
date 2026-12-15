defmodule BreeWeb.Api.GitController do
  @moduledoc "An organization's git connections and repositories (ADR 0017)."
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Git
  alias BreeWeb.Api.{Errors, JSON}

  plug :require_scope, "write" when action in [:connect, :add_repository, :update_repository]

  def connections(conn, _params),
    do: json(conn, %{connections: Enum.map(Git.connections(conn.assigns.scope), &JSON.render/1)})

  def connect(conn, %{"provider" => provider} = params) do
    case Git.connect(conn.assigns.scope, provider, params["external_id"]) do
      {:ok, connection} ->
        conn |> put_status(201) |> json(%{result: "created", connection: JSON.render(connection)})

      {:ok, connection, :unchanged} ->
        json(conn, %{result: "unchanged", connection: JSON.render(connection)})

      {:error, reason} ->
        send_git_error(conn, reason)
    end
  end

  def repositories(conn, _params),
    do:
      json(conn, %{repositories: Enum.map(Git.repositories(conn.assigns.scope), &JSON.render/1)})

  def add_repository(conn, %{"path" => path}) do
    case Git.add_repository(conn.assigns.scope, path) do
      {:ok, repo} -> conn |> put_status(201) |> json(%{repository: JSON.render(repo)})
      {:error, reason} -> send_git_error(conn, reason)
    end
  end

  def update_repository(conn, %{"path" => path, "push_branches" => patterns}) do
    case Git.set_push_branches(conn.assigns.scope, path, patterns) do
      {:ok, repo} -> json(conn, %{repository: JSON.render(repo)})
      {:error, reason} -> send_git_error(conn, reason)
    end
  end

  def update_repository(conn, _params),
    do: Errors.send_error(conn, 400, "invalid", "path and push_branches are required")

  @doc false
  def send_git_error(conn, reason) do
    {status, code, message} = describe(reason)
    Errors.send_error(conn, status, code, message)
  end

  defp describe(:not_an_owner),
    do: {403, "forbidden", "only an owner of this organization can change its git setup"}

  defp describe(:unknown_provider),
    do: {404, "not_found", "this install doesn't know that git provider"}

  defp describe({:not_linked, provider}),
    do: {403, "not_linked", "link your #{provider} account first: bree auth link #{provider}"}

  defp describe(:none_connectable),
    do:
      {404, "not_found", "the app isn't installed anywhere you have access to; install it first"}

  defp describe(:not_connectable),
    do: {404, "not_found", "no installation with that id that you have access to"}

  defp describe({:choose, accounts}),
    do:
      {409, "choose",
       "you can connect more than one; pick one with --id: " <>
         Enum.map_join(accounts, ", ", &"#{&1.account} (#{&1.external_id})")}

  defp describe(:already_connected),
    do: {409, "conflict", "that account is already connected to an organization"}

  defp describe(:invalid_path),
    do: {400, "invalid", "a repository is owner/name, or host/owner/name"}

  defp describe(:no_connection),
    do:
      {404, "not_found",
       "no connection for that repository's owner; connect it first: bree git connect"}

  defp describe(:invalid_patterns),
    do:
      {400, "invalid", "push_branches is a list of up to 50 branch patterns, such as bree/* or *"}

  defp describe(:ambiguous),
    do: {409, "ambiguous", "more than one match; add the host: host/owner/name"}

  defp describe(:not_found),
    do: {404, "not_found", "no such repository, or the connection can't see it"}

  defp describe(:suspended),
    do:
      {409, "suspended",
       "Bree's app installation on that account is suspended; an owner of the account can unsuspend it"}

  defp describe(:not_connected), do: {409, "not_connected", "the repository's connection is gone"}
  defp describe(%{message: message}), do: {502, "builder", message}
  defp describe(message) when is_binary(message), do: {502, "provider", message}
end
