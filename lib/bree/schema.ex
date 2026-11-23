defmodule Bree.Schema do
  @moduledoc "Shared schema defaults: UUIDv7 keys and microsecond UTC timestamps."

  defmacro __using__(_opts) do
    quote do
      use Ecto.Schema
      import Ecto.Changeset
      @primary_key {:id, UUIDv7, autogenerate: true}
      @foreign_key_type :binary_id
      @timestamps_opts [type: :utc_datetime_usec]
    end
  end
end
