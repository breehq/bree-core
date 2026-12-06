defmodule Bree.Auth.SetupCodes do
  @moduledoc """
  The one-time code that lets the first person on a fresh install become an
  instance admin (ADR 0011). Issued at boot while the install has no
  organizations and no admins; an operator can issue a new one at any time.
  Issuing a code retires every unused one.
  """
  require Logger
  import Ecto.Query
  alias Bree.{Audit, Repo}
  alias Bree.Accounts.Organization
  alias Bree.Auth.{Secret, SetupCode}
  alias Bree.People.InstanceAdmin

  @ttl_hours 24

  def child_spec(_), do: %{id: __MODULE__, start: {__MODULE__, :start_link, []}}

  def start_link do
    cond do
      not announce?() or not needed?() ->
        :ok

      # Restarting mustn't retire a code someone is signing up with.
      outstanding?() ->
        Logger.warning(
          "This install has no organizations and an unused setup code. Lost it? Issue a new one: mix bree.setup_code, or in a release, bin/bree eval Bree.Release.setup_code"
        )

      true ->
        # Nodes of a new install start together: one of them issues the code.
        Repo.system(fn ->
          Repo.transact(fn ->
            Repo.query!("SELECT pg_advisory_xact_lock(hashtext('bree.setup_code'))")
            {:ok, if(outstanding?(), do: nil, else: issue())}
          end)
        end)
        |> case do
          {:ok, nil} -> :ok
          {:ok, code} -> announce(code)
        end
    end

    :ignore
  end

  defp outstanding? do
    now = DateTime.utc_now()

    Repo.system(fn ->
      Repo.exists?(from c in SetupCode, where: is_nil(c.used_at) and c.expires_at > ^now)
    end)
  end

  defp announce(code) do
    Logger.warning(
      """
      This install has no organizations. Set it up with:

          bree auth signup --server <this server's URL> --setup-code #{code}

      The code works once and expires in #{@ttl_hours} hours.
      """,
      secret: true
    )
  end

  def needed? do
    Repo.system(fn ->
      not Repo.exists?(Organization) and not Repo.exists?(InstanceAdmin)
    end)
  end

  @doc "Issues a new setup code and retires unused ones. Returns the plaintext once."
  def issue do
    code = Secret.code(3)
    now = DateTime.utc_now()

    Repo.system(fn ->
      Repo.transact(fn ->
        Repo.update_all(from(c in SetupCode, where: is_nil(c.used_at) and c.expires_at > ^now),
          set: [expires_at: now]
        )

        Repo.insert!(%SetupCode{
          code_hash: Secret.hash(code),
          expires_at: DateTime.add(now, @ttl_hours, :hour)
        })

        Audit.record!(nil, "setup_code.issued")
        {:ok, code}
      end)
    end)
    |> then(fn {:ok, code} -> code end)
  end

  @doc "The usable setup code matching `code`, or an error."
  def verify(code) do
    hash = code |> Secret.normalize_code() |> Secret.hash()
    now = DateTime.utc_now()

    Repo.system(fn ->
      Repo.one(
        from c in SetupCode,
          where: c.code_hash == ^hash and is_nil(c.used_at) and c.expires_at > ^now
      )
    end)
    |> case do
      nil -> {:error, :invalid_setup_code}
      code -> {:ok, code}
    end
  end

  def usable?(nil), do: false

  def usable?(id) do
    now = DateTime.utc_now()

    Repo.system(fn ->
      Repo.exists?(
        from c in SetupCode, where: c.id == ^id and is_nil(c.used_at) and c.expires_at > ^now
      )
    end)
  end

  @doc "Uses the code for `user_id`, making them an instance admin. Fails if it was used meanwhile."
  def redeem(id, user_id) do
    now = DateTime.utc_now()

    Repo.system(fn ->
      Repo.transact(fn ->
        case Repo.update_all(
               from(c in SetupCode,
                 where: c.id == ^id and is_nil(c.used_at) and c.expires_at > ^now
               ),
               set: [used_at: now, used_by_id: user_id]
             ) do
          {1, _} ->
            Repo.insert!(%InstanceAdmin{user_id: user_id, granted_at: now},
              on_conflict: :nothing
            )

            Audit.record!(nil, "instance_admin.granted", user_id: user_id)
            {:ok, :admin}

          {0, _} ->
            {:error, :invalid_setup_code}
        end
      end)
    end)
  end

  defp announce?, do: Application.get_env(:bree, __MODULE__, [])[:announce] != false
end
