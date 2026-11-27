defmodule Bree.GitProvider do
  @moduledoc """
  What differs between git providers (ADR 0017). GitHub is the first; each
  provider is a module implementing this behaviour, and nothing outside these
  modules knows a provider's conventions. Callbacks are added as features need
  them: connecting, minting tokens and API actions come next.
  """

  @type identity :: %{subject: String.t(), login: String.t()}

  @doc "The provider's id, as stored with identities and repositories."
  @callback id() :: String.t()

  @doc "The address commits use to link to the person's account without exposing their email."
  @callback commit_email(identity) :: String.t()

  @type delivery :: %{id: String.t(), event: String.t()}

  @doc """
  Checks that a webhook delivery came from the provider: its signature over the
  raw body, with the install's webhook secret. Anything unverifiable is refused.
  """
  @callback verify_webhook(headers :: [{String.t(), String.t()}], body :: binary) ::
              {:ok, delivery}
              | {:error, :not_configured | :unsigned | :bad_signature | :malformed}

  @doc "The provider module for an id, or nil for one this install doesn't know."
  @spec get(String.t()) :: module | nil
  def get(id), do: Map.get(providers(), id)

  defp providers do
    for p <- Application.get_env(:bree, __MODULE__, [])[:providers] || [Bree.GitProviders.GitHub],
        into: %{},
        do: {p.id(), p}
  end
end
