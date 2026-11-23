defmodule Bree.Policy do
  @moduledoc """
  Decisions the core makes in code. Permission requests from a harness are
  information about what it's about to do inside its sandbox; the sandbox and the
  gateways are what contain it.
  """

  alias Bree.Agents.Agent

  @doc """
  Answers a harness permission request. Returns `{:allow | :reject, option_id}`.
  Inside a sandbox, with no credentials in it and egress enforced by the gateway,
  agents may act; a request without an allow option is rejected.
  """
  def permission(%Agent{}, %{"options" => options}) when is_list(options) do
    case pick(options, ["allow_once", "allow_always"]) do
      nil -> {:reject, pick(options, ["reject_once", "reject_always"])}
      id -> {:allow, id}
    end
  end

  def permission(%Agent{}, _request), do: {:reject, nil}

  defp pick(options, kinds) do
    Enum.find_value(kinds, fn kind ->
      Enum.find_value(options, fn o -> o["kind"] == kind && o["optionId"] end)
    end)
  end
end
