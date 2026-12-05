defmodule Bree.Auth.DeviceFlow do
  @moduledoc """
  CLI sign-in with the OAuth device authorization grant (RFC 8628, ADR 0011).
  The CLI starts an authorization and holds its device code; a person opens the
  verification page, signs in, checks the user code and approves or denies.
  The CLI's token request can wait for that decision instead of polling.
  """
  import Ecto.Query
  alias Bree.{Audit, Repo}
  alias Bree.Auth.{DeviceAuthorization, Secret, Sessions, SetupCodes}
  alias Bree.People.User

  @ttl 600
  @interval 5
  @scopes ~w(read write setup)
  @max_wait 25

  def scopes, do: @scopes
  def max_wait, do: @max_wait

  @doc "Starts an authorization. `read` is always granted; a setup code must be usable now."
  def start(attrs) do
    label =
      attrs |> Map.get("client_label", "") |> to_string() |> String.trim() |> String.slice(0, 120)

    scopes = attrs |> Map.get("scopes", []) |> List.wrap()

    with :ok <- check_label(label),
         :ok <- check_scopes(scopes),
         {:ok, setup_code_id} <- setup_code(attrs["setup_code"]) do
      {device_code, hash} = Secret.token("bree_dc_")
      scopes = Enum.uniq(["read" | scopes ++ if(setup_code_id, do: ["setup"], else: [])])

      auth =
        Repo.system(fn ->
          Repo.insert!(%DeviceAuthorization{
            device_code_hash: hash,
            user_code: unique_user_code(),
            client_label: label,
            scopes: Enum.filter(@scopes, &(&1 in scopes)),
            setup_code_id: setup_code_id,
            status: "pending",
            expires_at: DateTime.add(DateTime.utc_now(), @ttl)
          })
        end)

      {:ok, auth, %{device_code: device_code, expires_in: @ttl, interval: @interval}}
    end
  end

  defp check_label(""), do: {:error, :invalid_request, "client_label is required"}
  defp check_label(_), do: :ok

  defp check_scopes(scopes) do
    case Enum.reject(scopes, &(&1 in @scopes)) do
      [] -> :ok
      bad -> {:error, :invalid_scope, "unknown scopes: #{Enum.join(bad, ", ")}"}
    end
  end

  defp setup_code(nil), do: {:ok, nil}
  defp setup_code(""), do: {:ok, nil}

  defp setup_code(code) do
    case SetupCodes.verify(code) do
      {:ok, c} -> {:ok, c.id}
      {:error, _} -> {:error, :invalid_setup_code, "the setup code is wrong, used or expired"}
    end
  end

  defp unique_user_code do
    code = Secret.code(2)

    if Repo.exists?(
         from a in DeviceAuthorization, where: a.user_code == ^code and a.status == "pending"
       ),
       do: unique_user_code(),
       else: code
  end

  @doc "The pending, unexpired authorization for a typed user code."
  def pending(user_code) do
    code = Secret.normalize_code(user_code)
    now = DateTime.utc_now()

    Repo.system(fn ->
      Repo.one(
        from a in DeviceAuthorization,
          where: a.user_code == ^code and a.status == "pending" and a.expires_at > ^now
      )
    end)
    |> case do
      nil -> {:error, :not_found}
      auth -> {:ok, auth}
    end
  end

  @doc "Approves for `user`. With a setup code, the user becomes an instance admin first."
  def approve(%DeviceAuthorization{} = auth, %User{} = user) do
    Repo.system(fn ->
      Repo.transact(fn ->
        with {:ok, auth} <- decide(auth, "approved", user),
             :ok <- redeem_setup_code(auth, user) do
          Audit.record!(nil, "device.approved",
            user_id: user.id,
            subject: auth,
            data: %{client: auth.client_label, scopes: auth.scopes}
          )

          {:ok, auth}
        end
      end)
    end)
    |> announce()
  end

  defp redeem_setup_code(%{setup_code_id: nil}, _user), do: :ok

  defp redeem_setup_code(%{setup_code_id: id}, user) do
    case SetupCodes.redeem(id, user.id) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :invalid_setup_code}
    end
  end

  def deny(%DeviceAuthorization{} = auth, %User{} = user) do
    Repo.system(fn ->
      with {:ok, auth} <- decide(auth, "denied", user) do
        Audit.record!(nil, "device.denied", user_id: user.id, subject: auth)
        {:ok, auth}
      end
    end)
    |> announce()
  end

  defp announce({:ok, auth} = result) do
    Phoenix.PubSub.broadcast(Bree.PubSub, topic(auth.id), :decided)
    result
  end

  defp announce(error), do: error

  defp decide(auth, status, user) do
    now = DateTime.utc_now()

    Repo.system(fn ->
      Repo.update_all(
        from(a in DeviceAuthorization,
          where: a.id == ^auth.id and a.status == "pending" and a.expires_at > ^now,
          select: a
        ),
        set: [status: status, user_id: user.id, decided_at: now, updated_at: now]
      )
    end)
    |> case do
      {1, [auth]} -> {:ok, auth}
      {0, _} -> {:error, :expired_token}
    end
  end

  @doc """
  The token request for a device code. Waits up to `wait` seconds (at most
  #{@max_wait}) for a decision while one is pending. Each approval is exchanged once.
  """
  def exchange(device_code, wait \\ 0) do
    case lookup(device_code) do
      nil ->
        {:error, :invalid_grant}

      %{status: "pending"} = auth ->
        if expired?(auth), do: {:error, :expired_token}, else: await(auth, min(wait, @max_wait))

      auth ->
        conclude(auth)
    end
  end

  defp await(auth, wait) when wait > 0 do
    Phoenix.PubSub.subscribe(Bree.PubSub, topic(auth.id))

    wait_ms =
      min(wait * 1000, max(DateTime.diff(auth.expires_at, DateTime.utc_now(), :millisecond), 0))

    auth = decided(auth, System.monotonic_time(:millisecond) + wait_ms)
    Phoenix.PubSub.unsubscribe(Bree.PubSub, topic(auth.id))
    conclude(auth)
  end

  defp await(_auth, _wait), do: {:error, :authorization_pending}

  # The authorization once it's decided, or as it is at the deadline.
  defp decided(auth, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      :decided -> :ok
    after
      min(remaining, Bree.recheck_ms()) -> :ok
    end

    case reload(auth) do
      %{status: "pending"} = auth when remaining > 0 ->
        if Bree.Instance.draining?(), do: auth, else: decided(auth, deadline)

      auth ->
        auth
    end
  end

  defp conclude(%{status: "pending"} = auth),
    do: if(expired?(auth), do: {:error, :expired_token}, else: {:error, :authorization_pending})

  defp conclude(%{status: "denied"}), do: {:error, :access_denied}

  defp conclude(%{status: "approved"} = auth) do
    now = DateTime.utc_now()

    claimed =
      Repo.system(fn ->
        Repo.update_all(
          from(a in DeviceAuthorization, where: a.id == ^auth.id and is_nil(a.consumed_at)),
          set: [consumed_at: now]
        )
      end)

    case claimed do
      {1, _} ->
        {:ok, _session, tokens} = Sessions.create(auth.user_id, auth.client_label, auth.scopes)
        {:ok, tokens}

      {0, _} ->
        {:error, :invalid_grant}
    end
  end

  defp lookup(device_code) when is_binary(device_code) do
    hash = Secret.hash(device_code)
    Repo.system(fn -> Repo.get_by(DeviceAuthorization, device_code_hash: hash) end)
  end

  defp lookup(_), do: nil

  defp reload(auth), do: Repo.system(fn -> Repo.get!(DeviceAuthorization, auth.id) end)
  defp expired?(auth), do: DateTime.compare(auth.expires_at, DateTime.utc_now()) != :gt
  defp topic(id), do: "device:" <> id
end
