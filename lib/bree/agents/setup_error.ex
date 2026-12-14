defmodule Bree.Agents.SetupError do
  @moduledoc """
  Why an agent's sandbox can't be set up, when an owner can fix it. `code`
  says what they need to do: `runtime_failed` (retry the organization's
  runtime), `no_model_access` (add a model credential) or `network_refused`
  (widen the network ceiling, or change what the environment requests).
  """
  defexception [:code, :message]

  @type t :: %__MODULE__{code: String.t(), message: String.t()}

  def codes, do: ~w(runtime_failed no_model_access network_refused)
end
