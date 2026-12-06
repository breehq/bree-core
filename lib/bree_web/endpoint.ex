defmodule BreeWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :bree

  @session_options [
    store: :cookie,
    key: "_bree_key",
    signing_salt: "KIoBAhOq",
    same_site: "Lax",
    http_only: true,
    max_age: 86_400
  ]

  plug Plug.Static,
    at: "/",
    from: :bree,
    gzip: not code_reloading?,
    only: BreeWeb.static_paths(),
    raise_on_missing_only: code_reloading?

  if code_reloading? do
    plug Phoenix.CodeReloader
    plug Phoenix.Ecto.CheckRepoStatus, otp_app: :bree
  end

  plug BreeWeb.Health
  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug :route

  defp route(conn, _opts) do
    BreeWeb.Router.call(conn, [])
  rescue
    error -> BreeWeb.Unavailable.answer(conn, error, __STACKTRACE__)
  end
end
