defmodule Bree.People.InstanceAdmin do
  @moduledoc "A user who may create organizations on this install."
  use Ecto.Schema

  @primary_key {:user_id, :binary_id, autogenerate: false}
  schema "instance_admins" do
    field :granted_at, :utc_datetime_usec
  end
end
