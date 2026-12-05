defmodule Bree.Claims.Lost do
  @moduledoc "Raised in a process whose claim another instance has taken: what it was about to write isn't written."
  defexception [:kind, :key, :epoch]

  @impl true
  def message(%{kind: kind, key: key, epoch: epoch}),
    do: "this instance no longer owns #{kind} #{key} at epoch #{epoch}"
end
