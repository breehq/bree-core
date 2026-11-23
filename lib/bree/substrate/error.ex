defmodule Bree.Substrate.Error do
  @moduledoc """
  A failed call to Substrate: the gRPC status code, its name and the message.
  Local failures (an unreadable token, an invalid rule) use the closest gRPC code.
  """

  @enforce_keys [:status, :code, :message]
  defstruct [:status, :code, :message]

  @type code ::
          :ok
          | :cancelled
          | :unknown
          | :invalid_argument
          | :deadline_exceeded
          | :not_found
          | :already_exists
          | :permission_denied
          | :resource_exhausted
          | :failed_precondition
          | :aborted
          | :out_of_range
          | :unimplemented
          | :internal
          | :unavailable
          | :data_loss
          | :unauthenticated

  @type t :: %__MODULE__{status: non_neg_integer(), code: code(), message: String.t()}

  @codes %{
    0 => :ok,
    1 => :cancelled,
    2 => :unknown,
    3 => :invalid_argument,
    4 => :deadline_exceeded,
    5 => :not_found,
    6 => :already_exists,
    7 => :permission_denied,
    8 => :resource_exhausted,
    9 => :failed_precondition,
    10 => :aborted,
    11 => :out_of_range,
    12 => :unimplemented,
    13 => :internal,
    14 => :unavailable,
    15 => :data_loss,
    16 => :unauthenticated
  }

  @statuses Map.new(@codes, fn {status, code} -> {code, status} end)

  @doc "Builds an error from a gRPC status code (integer) or its name (atom)."
  @spec new(non_neg_integer() | code(), String.t() | nil) :: t()
  def new(code, message) when is_atom(code), do: new(Map.fetch!(@statuses, code), message)

  def new(status, message) when is_integer(status) do
    %__MODULE__{status: status, code: Map.get(@codes, status, :unknown), message: message || ""}
  end
end
