defmodule Bree.Repo.ScopeError do
  @moduledoc "A database call made without a scope, or one that tried to switch scope mid-transaction."
  defexception [:message]
end
