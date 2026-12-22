defmodule Bree.Apps.Assertion do
  @moduledoc """
  Checks an app's assertion (ADR 0039): a JWT signed with one of the app's
  keys, for this server, one organization and one resource, good for at most
  five minutes.
  """

  alias Bree.Repo
  alias Bree.Apps.{App, Keys}

  @algs ~w(ES256 RS256 PS256 EdDSA)
  @max_life 300
  @leeway 30

  @doc "The app and what it vouches for. Spending the assertion's id is the caller's job."
  def verify(token, audience) when is_binary(token) and byte_size(token) <= 32_768 do
    with {:ok, kid, alg, name} <- peek(token),
         {:ok, app} <- app(name),
         {:ok, key} <- key(app, kid, alg),
         {:ok, claims} <- check_signature(key, alg, token),
         {:ok, vouched} <- check_claims(claims, app, audience) do
      {:ok, app, vouched}
    end
  end

  def verify(_, _), do: {:error, :malformed}

  defp peek(token) do
    with {_, %{"kid" => kid, "alg" => alg}} when is_binary(kid) <-
           token |> JOSE.JWT.peek_protected() |> JOSE.JWS.to_map(),
         :ok <- if(alg in @algs, do: :ok, else: {:error, :unsupported_alg}),
         %JOSE.JWT{fields: %{"iss" => iss}} when is_binary(iss) <- JOSE.JWT.peek_payload(token) do
      {:ok, kid, alg, iss}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  catch
    _, _ -> {:error, :malformed}
  end

  defp app(name) do
    case Repo.system(fn -> Repo.get_by(App, name: name) end) do
      %App{disabled_at: nil} = app -> {:ok, app}
      %App{} -> {:error, :disabled}
      nil -> {:error, :bad_issuer}
    end
  end

  defp key(app, kid, alg) do
    case Keys.find(app, kid) do
      {:ok, %{"alg" => other}} when other != alg -> {:error, :unsupported_alg}
      {:ok, %{"use" => use}} when use != "sig" -> {:error, :unknown_kid}
      {:ok, key} -> {:ok, key}
      :error -> {:error, :unknown_kid}
    end
  end

  defp check_signature(key, alg, token) do
    case JOSE.JWT.verify_strict(JOSE.JWK.from_map(key), [alg], token) do
      {true, %JOSE.JWT{fields: claims}, _} -> {:ok, claims}
      _ -> {:error, :bad_signature}
    end
  rescue
    _ -> {:error, :bad_signature}
  catch
    _, _ -> {:error, :bad_signature}
  end

  defp check_claims(claims, app, audience) do
    now = System.system_time(:second)
    %{"exp" => exp, "iat" => iat} = Map.merge(%{"exp" => nil, "iat" => nil}, claims)

    cond do
      claims["iss"] != app.name ->
        {:error, :bad_issuer}

      not audience?(claims["aud"], audience) ->
        {:error, :bad_audience}

      not (is_integer(exp) and exp > now) ->
        {:error, :expired}

      not (is_integer(iat) and iat <= now + @leeway) ->
        {:error, :issued_in_the_future}

      exp - iat > @max_life or exp <= iat ->
        {:error, :lives_too_long}

      not (is_nil(claims["nbf"]) or (is_integer(claims["nbf"]) and claims["nbf"] <= now + @leeway)) ->
        {:error, :not_yet_valid}

      true ->
        vouched(claims, app, now)
    end
  end

  defp audience?(aud, expected), do: expected in List.wrap(aud)

  defp vouched(claims, app, now) do
    with {:ok, jti} <- text(claims["jti"], :jti),
         {:ok, org} <- text(claims["org"], :org),
         {:ok, sub} <- optional(claims["sub"], :sub),
         {:ok, name} <- optional(claims["name"], :name),
         {:ok, email} <- optional(claims["email"], :email),
         %{"id" => resource, "audience" => audience} <- claims["resource"] || :resource,
         {:ok, resource} <- text(resource, :resource),
         {:ok, audience} <- text(audience, :resource),
         :ok <- profile(claims["profile"], app),
         :ok <- version(claims["version"], claims["profile"]),
         {:ok, credential, expires_at} <- credential(claims["credential"], now) do
      {:ok,
       %{
         jti: jti,
         org: org,
         sub: sub,
         name: name,
         email: if(claims["email_verified"] == true && email, do: String.downcase(email)),
         resource: resource,
         audience: audience,
         profile: claims["profile"],
         version: claims["version"],
         credential: credential,
         credential_expires_at: expires_at,
         expires_at: DateTime.from_unix!(claims["exp"])
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, {:claim, :resource}}
    end
  end

  defp text(value, claim) do
    if is_binary(value) and value != "" and String.length(value) <= 200 and
         String.valid?(value) and not (value =~ ~r/[\x00-\x1f\x7f]/),
       do: {:ok, value},
       else: {:error, {:claim, claim}}
  end

  defp optional(nil, _claim), do: {:ok, nil}
  defp optional(value, claim), do: text(value, claim)

  defp profile(nil, _app), do: :ok

  defp profile(profile, app),
    do: if(profile in app.profiles, do: :ok, else: {:error, {:claim, :profile}})

  defp version(nil, _profile), do: :ok

  defp version(number, profile)
       when is_integer(number) and number > 0 and number < 1_000_000_000 and is_binary(profile),
       do: :ok

  defp version(_, _), do: {:error, {:claim, :version}}

  defp credential(%{"access_token" => token, "expires_at" => at}, now)
       when is_binary(token) and token != "" and byte_size(token) <= 8_192 and is_integer(at) do
    cond do
      token =~ ~r/[^\x21-\x7e]/ -> {:error, {:claim, :credential}}
      at <= now -> {:error, :credential_expired}
      true -> {:ok, token, DateTime.from_unix!(min(at, now + 31_536_000))}
    end
  end

  defp credential(_, _), do: {:error, {:claim, :credential}}
end
