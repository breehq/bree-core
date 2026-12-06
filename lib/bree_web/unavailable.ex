defmodule BreeWeb.Unavailable do
  @moduledoc """
  What a request is answered when the database couldn't be asked: 503, which
  says to send it again. Any other error is raised as it was.
  """
  require Logger
  import Plug.Conn

  @doc "Answers a request that raised `error`, or raises it again."
  def answer(conn, error, stacktrace) do
    if Bree.Repo.unavailable?(reason(error)) do
      Logger.warning("request refused, the database can't be reached: #{conn.request_path}")

      conn
      |> put_resp_header("retry-after", "1")
      |> BreeWeb.Api.Errors.send_error(503, "unavailable", "try again in a moment")
    else
      reraise error, stacktrace
    end
  end

  defp reason(%Plug.Conn.WrapperError{reason: reason}), do: reason
  defp reason(error), do: error
end
