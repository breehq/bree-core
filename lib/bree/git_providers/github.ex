defmodule Bree.GitProviders.GitHub do
  @moduledoc "GitHub as a git provider (ADR 0017). The install's app is `Bree.GitProviders.GitHub.App`."
  @behaviour Bree.GitProvider

  alias Bree.GitProviders.GitHub.App

  @impl true
  def id, do: "github"

  @impl true
  def commit_email(%{subject: id, login: login}), do: "#{id}+#{login}@users.noreply.github.com"

  @delivery ~r/^[0-9a-f-]{36}$/
  @event ~r/^[a-z_]{1,64}$/

  @impl true
  def verify_webhook(headers, body) do
    with {:ok, secret} <- secret(),
         {:ok, given} <- signature(header(headers, "x-hub-signature-256")),
         true <-
           Plug.Crypto.secure_compare(:crypto.mac(:hmac, :sha256, secret, body), given) ||
             {:error, :bad_signature},
         delivery when is_binary(delivery) <- header(headers, "x-github-delivery"),
         event when is_binary(event) <- header(headers, "x-github-event"),
         true <- delivery =~ @delivery and event =~ @event do
      {:ok, %{id: delivery, event: event}}
    else
      {:error, _} = error -> error
      _ -> {:error, :malformed}
    end
  end

  defp secret do
    case App.webhook_secret() do
      {:ok, secret} -> {:ok, secret}
      {:error, _} -> {:error, :not_configured}
    end
  end

  defp signature("sha256=" <> hex) when byte_size(hex) == 64 do
    case Base.decode16(hex, case: :mixed) do
      {:ok, mac} -> {:ok, mac}
      :error -> {:error, :bad_signature}
    end
  end

  defp signature(nil), do: {:error, :unsigned}
  defp signature(_), do: {:error, :bad_signature}

  defp header(headers, name) do
    case for({^name, v} <- headers, do: v) do
      [value] -> value
      _ -> nil
    end
  end
end
