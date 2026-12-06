defmodule Bree.Repo do
  @moduledoc """
  The core's way into Postgres (ADR 0009). A process declares whom it works for:
  one organization (`with_org/2`, `put_org/1`) or the system (`system/1`), which is
  only for finding out which organization something belongs to. Each call runs in
  a transaction that passes the scope to Postgres, whose row-level security
  enforces it. A call without a scope raises.

  A process that holds a coordinator's claim writes only while it still holds
  it (`Bree.Claims`).
  """

  alias Bree.Repo.Postgres, as: Pg
  alias Bree.Repo.ScopeError

  @scope :bree_repo_scope
  @tx_scope :bree_repo_tx_scope
  @result :bree_repo_result
  @after_commit :bree_repo_after_commit

  @type scope :: {:org, Ecto.UUID.t()} | :system

  @doc "Runs `fun` working for the organization `org_id`."
  def with_org(org_id, fun), do: with_scope({:org, uuid!(org_id)}, fun)

  @doc "Runs `fun` across organizations. Only for resolving which organization something belongs to."
  def system(fun), do: with_scope(:system, fun)

  @doc "Declares that the calling process works for `org_id` from now on."
  def put_org(org_id) do
    scope = {:org, uuid!(org_id)}

    case Process.get(@scope) do
      nil -> Process.put(@scope, scope)
      ^scope -> nil
      other -> raise ScopeError, "this process already works for #{inspect(other)}"
    end

    :ok
  end

  @spec scope() :: scope | nil
  def scope, do: Process.get(@scope)

  @unavailable ~w(admin_shutdown crash_shutdown cannot_connect_now too_many_connections
    read_only_sql_transaction)a

  @doc "Whether the error says the database couldn't be asked, not that what was asked is wrong."
  def unavailable?(%DBConnection.ConnectionError{}), do: true
  def unavailable?(%Postgrex.Error{postgres: %{code: code}}), do: code in @unavailable
  def unavailable?(_), do: false

  defp with_scope(scope, fun) do
    case Process.get(@tx_scope) do
      nil ->
        :ok

      ^scope ->
        :ok

      other ->
        raise ScopeError,
              "can't switch to #{inspect(scope)} inside a transaction for #{inspect(other)}"
    end

    previous = Process.put(@scope, scope)

    try do
      fun.()
    after
      if previous, do: Process.put(@scope, previous), else: Process.delete(@scope)
    end
  end

  defp uuid!(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> id
      :error -> raise ArgumentError, "not an organization id: #{inspect(id)}"
    end
  end

  ## Calls

  @reads [
    all: 1,
    one: 1,
    one!: 1,
    get: 2,
    get!: 2,
    get_by: 2,
    get_by!: 2,
    exists?: 1,
    preload: 2,
    reload: 1,
    reload!: 1
  ]

  @writes [
    insert: 1,
    insert!: 1,
    insert_all: 2,
    update: 1,
    update!: 1,
    update_all: 2,
    delete: 1,
    delete!: 1,
    delete_all: 1
  ]

  for {fence?, calls} <- [{false, @reads}, {true, @writes}], {name, arity} <- calls do
    args = Macro.generate_arguments(arity, __MODULE__)

    def unquote(name)(unquote_splicing(args), opts \\ []),
      do: run(fn -> Pg.unquote(name)(unquote_splicing(args), opts) end, unquote(fence?))
  end

  def aggregate(queryable, aggregate, field_or_opts \\ []),
    do: run(fn -> Pg.aggregate(queryable, aggregate, field_or_opts) end, false)

  def aggregate(queryable, aggregate, field, opts),
    do: run(fn -> Pg.aggregate(queryable, aggregate, field, opts) end, false)

  def query!(sql, params \\ [], opts \\ []),
    do: run(fn -> Pg.query!(sql, params, opts) end, true)

  def transact(fun, opts \\ []), do: run(fn -> Pg.transact(fun, opts) end, true)

  @doc """
  Runs `fun` once the caller's transaction has committed, or at once outside
  one. For telling other processes about rows they can only read then. Dropped
  when the transaction rolls back.
  """
  def after_commit(fun) when is_function(fun, 0) do
    case Process.get(@after_commit) do
      nil -> fun.()
      queued -> Process.put(@after_commit, [fun | queued])
    end

    :ok
  end

  defdelegate rollback(value), to: Pg
  defdelegate in_transaction?, to: Pg

  # A process that holds claims (ADR 0028) is fenced: each transaction in
  # which it writes checks them first.
  defp run(fun, fence?) do
    scope =
      Process.get(@scope) || raise ScopeError, "no organization scope for this database call"

    case Process.get(@tx_scope) do
      ^scope ->
        fun.()

      nil when fence? ->
        in_scoped_transaction(scope, fn ->
          Bree.Claims.check!()
          fun.()
        end)

      nil ->
        in_scoped_transaction(scope, fun)
    end
  end

  # A nested rollback inside `fun` (a failed `transact`) rolls this transaction back
  # too; the caller still gets `fun`'s own result.
  defp in_scoped_transaction(scope, fun) do
    Process.put(@after_commit, [])

    outcome =
      try do
        Pg.transaction(fn ->
          Process.put(@tx_scope, scope)

          try do
            declare(scope)
            result = fun.()
            Process.put(@result, result)
            result
          after
            Process.delete(@tx_scope)
          end
        end)
      catch
        kind, reason ->
          Process.delete(@after_commit)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    stashed = Process.delete(@result)
    queued = Process.delete(@after_commit) || []
    if match?({:ok, _}, outcome), do: queued |> Enum.reverse() |> Enum.each(& &1.())

    case outcome do
      {:ok, result} -> result
      {:error, _} when stashed != nil -> stashed
      {:error, reason} -> {:error, reason}
    end
  end

  defp declare({:org, org_id}),
    do:
      Pg.query!(
        "SELECT set_config('bree.org_id', $1, true), set_config('bree.system', '', true)",
        [org_id],
        log: false
      )

  defp declare(:system),
    do:
      Pg.query!(
        "SELECT set_config('bree.org_id', '', true), set_config('bree.system', 'on', true)",
        [],
        log: false
      )
end
