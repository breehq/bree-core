defmodule Bree.Auth.Provider do
  @moduledoc "A way to sign in (ADR 0011). Providers return only verified emails."

  @callback id() :: String.t()
  @callback label() :: String.t()
  @callback enabled?() :: boolean
  @callback authorize_url(state :: String.t(), redirect_uri :: String.t()) :: String.t()
  @callback identity(params :: map, redirect_uri :: String.t()) ::
              {:ok, Bree.People.identity_info()} | {:error, String.t()}

  @all [Bree.Auth.Providers.GitHub, Bree.Auth.Providers.Dev]

  def enabled, do: Enum.filter(@all, & &1.enabled?())
  def find(id), do: Enum.find(enabled(), &(&1.id() == id))
end
