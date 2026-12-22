defmodule BreeWeb.Pages do
  @moduledoc """
  The few browser pages Bree has (ADR 0010, 0011, 0036): signing in,
  approving a CLI sign-in, and a conversation's tasks and approvals. EEx with
  Phoenix.HTML's engine, so every value is escaped.
  """
  import Plug.Conn
  require EEx

  @pages ~w(layout enter_code confirm message sign_in dev_sign_in git_app_new git_app_created invite invite_accepted conversation app_link)a

  for page <- @pages do
    path = Path.join([__DIR__, "pages", "#{page}.html.eex"])
    @external_resource path
    EEx.function_from_file(:defp, page, path, [:assigns], engine: Phoenix.HTML.Engine)
  end

  @doc """
  Renders `page` inside the layout, with a CSP nonce for the theme script.
  `form_action` adds an origin the page's forms may post to; `wide` gives the
  page a wider card.
  """
  def render(conn, page, title, assigns, status \\ 200, opts \\ []) when page in @pages do
    form_action = Enum.join(["'self'" | List.wrap(opts[:form_action])], " ")
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    assigns = Map.put(assigns, :csrf, Plug.CSRFProtection.get_csrf_token())
    inner = apply_page(page, assigns)
    html = layout(%{title: title, nonce: nonce, inner: inner, wide: opts[:wide] == true})

    conn
    |> put_resp_header(
      "content-security-policy",
      "default-src 'none'; style-src 'unsafe-inline'; script-src 'nonce-#{nonce}'; " <>
        "form-action #{form_action}; frame-ancestors 'none'; base-uri 'none'"
    )
    |> put_resp_content_type("text/html")
    |> send_resp(status, Phoenix.HTML.Safe.to_iodata(html))
  end

  defp apply_page(:enter_code, a), do: enter_code(a)
  defp apply_page(:confirm, a), do: confirm(a)
  defp apply_page(:message, a), do: message(Map.merge(%{hint: nil, link: nil, tone: :neutral}, a))
  defp apply_page(:sign_in, a), do: sign_in(a)
  defp apply_page(:dev_sign_in, a), do: dev_sign_in(a)
  defp apply_page(:git_app_new, a), do: git_app_new(a)
  defp apply_page(:git_app_created, a), do: git_app_created(a)
  defp apply_page(:invite, a), do: invite(a)
  defp apply_page(:invite_accepted, a), do: invite_accepted(a)
  defp apply_page(:conversation, a), do: conversation(a)
  defp apply_page(:app_link, a), do: app_link(a)
end
