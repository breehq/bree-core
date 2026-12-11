defmodule Bree.Extensions.Fetch do
  @moduledoc """
  HTTP for extensions' sake, bounded (ADR 0030): a response body is cut off
  as it streams past its cap, compression is never asked for, and the whole
  request, not just each read, ends at its deadline. Every call the core
  makes to a worker or for a worker goes through here.
  """

  @doc """
  Sends a request (`Req` options) and returns `{:ok, %{status, headers, body}}`
  with the raw body, or `{:error, :too_large | :timeout | Exception.t()}`.
  """
  def request(opts, cap_bytes, deadline_ms) do
    collect = fn {:data, data}, {req, resp} ->
      body = (resp.body || "") <> data

      if byte_size(body) > cap_bytes,
        do:
          {:halt, {req, %{resp | body: body, private: Map.put(resp.private, :too_large, true)}}},
        else: {:cont, {req, %{resp | body: body}}}
    end

    task =
      Task.Supervisor.async_nolink(Bree.Extensions.FetchSupervisor, fn ->
        Req.request(
          Keyword.merge(opts,
            into: collect,
            decode_body: false,
            compressed: false,
            retry: false,
            redirect: false,
            receive_timeout: deadline_ms
          )
        )
      end)

    case Task.yield(task, deadline_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, %{private: %{too_large: true}}}} ->
        {:error, :too_large}

      {:ok, {:ok, resp}} ->
        {:ok,
         %{status: resp.status, headers: resp.headers, body: resp.body || "", response: resp}}

      {:ok, {:error, e}} ->
        {:error, e}

      nil ->
        {:error, :timeout}

      {:exit, reason} ->
        {:error, RuntimeError.exception("the request crashed: #{inspect(reason)}")}
    end
  end

  @doc "A body decoded as JSON when it is JSON, else as text."
  def decode(""), do: nil

  def decode(body) do
    case Jason.decode(body) do
      {:ok, v} -> v
      _ -> body
    end
  end

  @doc "A short description of a fetch error."
  def describe(:too_large), do: "the answer was too large"
  def describe(:timeout), do: "no answer in time"
  def describe(%{__exception__: true} = e), do: Exception.message(e)
  def describe(other), do: inspect(other)
end
