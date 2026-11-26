defmodule Bree.Auth.Providers.Dev do
  @moduledoc """
  Development sign-in: anyone can claim any email. Enabled only when dev routes
  are compiled in and `enabled: true` is configured, so it can't exist in a release.
  """
  @behaviour Bree.Auth.Provider

  @compiled Application.compile_env(:bree, :dev_routes, false)

  @impl true
  def id, do: "dev"
  @impl true
  def label, do: "Dev sign-in (any email)"

  @impl true
  def enabled?, do: @compiled and Application.get_env(:bree, __MODULE__, [])[:enabled] == true

  @impl true
  def authorize_url(state, _redirect_uri),
    do: "/auth/dev/form?" <> URI.encode_query(%{state: state})

  @impl true
  def identity(%{"email" => email} = params, _) when is_binary(email) do
    email = email |> String.trim() |> String.downcase()

    if email =~ ~r/^[^\s@]+@[^\s@]+$/ do
      {:ok,
       %{
         provider: id(),
         subject: email,
         login: email |> String.split("@") |> hd(),
         name: blank_to_nil(params["name"]),
         emails: [email]
       }}
    else
      {:error, "that isn't an email address"}
    end
  end

  def identity(_, _), do: {:error, "an email is required"}

  defp blank_to_nil(s) when is_binary(s),
    do: if(String.trim(s) == "", do: nil, else: String.trim(s))

  defp blank_to_nil(_), do: nil
end
