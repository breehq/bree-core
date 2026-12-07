defmodule Bree.Agents.SetupError do
  @moduledoc """
  Why an agent's sandbox can't be set up, when an owner can fix it. `code`
  says what they need to do: `runtime_failed` (retry the organization's
  runtime) or `no_model_access` (add a model credential).
  """
  defexception [:code, :message]

  @type t :: %__MODULE__{code: String.t(), message: String.t()}

  def codes, do: ~w(runtime_failed no_model_access)
end
