defmodule Bree.TestApp.Plug do
  @moduledoc false
  def init(fun), do: fun
  def call(conn, fun), do: fun.(conn, [])
end
