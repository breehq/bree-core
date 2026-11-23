defmodule Bree.Repo do
  use Ecto.Repo,
    otp_app: :bree,
    adapter: Ecto.Adapters.Postgres
end
