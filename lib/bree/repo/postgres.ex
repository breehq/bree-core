defmodule Bree.Repo.Postgres do
  @moduledoc "The Ecto repo. Domain code uses `Bree.Repo`, which scopes every call."
  use Ecto.Repo,
    otp_app: :bree,
    adapter: Ecto.Adapters.Postgres
end
