defmodule Bree.Approvals do
  @moduledoc """
  One way for people to decide what agents and extensions may do (ADR 0035):
  tool calls a rule says to ask about (ADR 0018), agents' requests for
  network access (ADR 0033) and versions of extensions (ADR 0030).

  An approval says what's asked, for whom, what the agent was doing, who may
  decide and until when. It's put to people as Slack direct messages with a
  button per option, and through the API and `bree approvals`. Deciding locks
  it, so exactly one decision counts; then every message that asked shows the
  outcome, and whoever waits on it hears at once. A pending approval nobody
  decides by `expires_at` expires, which counts as a decline.

  Each kind decides who may choose which option and what deciding does
  (`Bree.Approvals.Kind`); this module does the rest the same way for all.
  """

  import Ecto.Query
  require Logger
  alias Bree.{Jobs, Repo, Scope}
  alias Bree.Accounts.Principal
  alias Bree.Approvals.{Approval, Message}
  alias Bree.Conversations.Conversation

  @kinds %{
    "tool_call" => Bree.Tools.Approvals,
    "network_access" => Bree.Network.Requests,
    "extension_version" => Bree.Extensions.Approvals,
    "profile_activation" => Bree.Profiles.Approvals
  }

  @doc "The module that implements an approval's kind."
  def kind(%Approval{kind: k}), do: Map.fetch!(@kinds, k)
  def kind(k) when is_binary(k), do: Map.fetch!(@kinds, k)

  ## Asking

  @doc """
  Records a pending approval (`attrs` are its fields) and, once the
  transaction commits, asks its recipients in Slack unless `ask: false`.
  """
  def create!(attrs, opts \\ []) do
    approval = Repo.insert!(struct(Approval, Map.put(attrs, :status, "pending")))

    Bree.Activity.publish(approval.org_id, "approval.requested", activity(approval))

    Logger.info("approval requested",
      org_id: approval.org_id,
      approval_id: approval.id,
      approval_kind: approval.kind,
      agent_id: approval.agent_id,
      task_id: approval.task_id
    )

    if Keyword.get(opts, :ask, true),
      do: Repo.after_commit(fn -> Bree.Approvals.Slack.ask(approval) end)

    Bree.Surfaces.task_waiting_changed(approval.task_id)
    approval
  end

  ## Deciding

  @doc """
  Decides a pending approval as the person in `scope`: `{:approve, option}`
  (nil for their first option) or `:decline`. Only people decide, and what a
  connected app's conversation asks only through the app, which passes that
  conversation as `app_conversation` (ADR 0039).
  """
  def decide(
        %Scope{org: org, principal: principal} = scope,
        id,
        decision,
        app_conversation \\ nil
      ) do
    Repo.with_org(org.id, fn ->
      Repo.transact(fn ->
        with %Principal{kind: "human"} <- principal || {:error, :forbidden},
             {:ok, approval} <- locked(org.id, id),
             :ok <- decided_here(approval, app_conversation),
             :ok <- still_pending(approval),
             {:ok, decision} <- allowed(approval, principal, decision) do
          kind(approval).decide(scope, approval, decision)
        else
          %Principal{} -> {:error, :forbidden}
          other -> other
        end
      end)
    end)
  end

  # The kind checks who may choose what; here only the option's name.
  defp allowed(_approval, _principal, :decline), do: {:ok, :decline}

  defp allowed(approval, principal, {:approve, nil}) do
    case kind(approval).options(approval, principal) do
      [first | _] -> {:ok, {:approve, first}}
      [] -> {:ok, {:approve, hd(all_options(approval))}}
    end
  end

  defp allowed(approval, _principal, {:approve, option}) do
    if option in all_options(approval),
      do: {:ok, {:approve, option}},
      else:
        {:error,
         {:invalid, "the options are #{Enum.join(all_options(approval), ", ")}, not #{option}"}}
  end

  defp decided_here(approval, nil) do
    if app_conversation?(approval),
      do:
        {:error,
         {:forbidden, "only the person it's for can decide this, in the app that asked for it"}},
      else: :ok
  end

  defp decided_here(%Approval{conversation_id: id}, id), do: :ok
  defp decided_here(_approval, _conversation_id), do: {:error, :not_found}

  defp app_conversation?(%Approval{conversation_id: nil}), do: false

  defp app_conversation?(%Approval{conversation_id: id}),
    do: Repo.exists?(where(app_conversations(), [c], c.id == ^id))

  defp app_conversations,
    do: from(c in Conversation, where: not is_nil(c.app_id), select: c.id)

  @doc "Every approve option a kind has."
  def all_options(%Approval{kind: "tool_call"}), do: ~w(once session)
  def all_options(%Approval{kind: "network_access"}), do: ~w(task baseline)
  def all_options(%Approval{kind: "extension_version"}), do: ~w(approve)
  def all_options(%Approval{kind: "profile_activation"}), do: ~w(approve)

  @doc false
  def locked(org_id, id) do
    with {:ok, id} <- Ecto.UUID.cast(id || ""),
         %Approval{} = a <-
           Repo.one(
             from a in Approval, where: a.id == ^id and a.org_id == ^org_id, lock: "FOR UPDATE"
           ) do
      {:ok, a}
    else
      _ -> {:error, :not_found}
    end
  end

  defp still_pending(%Approval{status: "pending", expires_at: nil}), do: :ok

  defp still_pending(%Approval{status: "pending", expires_at: at}) do
    if DateTime.before?(at, DateTime.utc_now()),
      do: {:error, {:not_pending, "expired"}},
      else: :ok
  end

  defp still_pending(%Approval{status: s}), do: {:error, {:not_pending, s}}

  @doc """
  Closes an approval with its outcome, in the caller's transaction: the
  messages that asked are edited to show it, and whoever waits on it hears.
  `by` is the principal who decided, or nil.
  """
  def close!(%Approval{} = a, status, decision \\ nil, by \\ nil) do
    now = DateTime.utc_now()

    a =
      a
      |> Ecto.Changeset.change(
        status: status,
        decision: decision,
        decided_by_id: by && by.id,
        decided_at: if(by, do: now, else: a.decided_at)
      )
      |> Repo.update!()

    Bree.Activity.publish(a.org_id, "approval.decided", activity(a, by))

    Logger.info("approval #{status}",
      org_id: a.org_id,
      approval_id: a.id,
      approval_kind: a.kind,
      agent_id: a.agent_id,
      task_id: a.task_id,
      principal_id: by && by.id,
      decision: decision
    )

    if Repo.exists?(from m in Message, where: m.approval_id == ^a.id and is_nil(m.closed_at)),
      do:
        Jobs.enqueue(
          Bree.Jobs.ApprovalClosed.new(%{
            org_id: a.org_id,
            approval_id: a.id,
            at: DateTime.to_unix(now)
          })
        )

    Repo.after_commit(fn ->
      Phoenix.PubSub.broadcast(Bree.PubSub, topic(a.id), {:approval_closed, a.id, status})
    end)

    Bree.Surfaces.task_waiting_changed(a.task_id)
    a
  end

  @doc "The pending approval of `kind` about `subject_id`, if there is one."
  def pending_for(kind, subject_id) do
    Repo.one(
      from a in Approval,
        where: a.kind == ^kind and a.subject_id == ^subject_id and a.status == "pending",
        order_by: [desc: a.inserted_at],
        limit: 1
    )
  end

  ## Waiting

  @doc false
  def topic(id), do: "approval:" <> id

  @doc """
  Waits, up to its expiry, for the approval to be decided, and returns it
  closed. Expires it when nobody decided in time. Checks the database every
  few seconds too, so a decision made where the broadcast was lost still
  counts.
  """
  def await(%Approval{} = a) do
    Phoenix.PubSub.subscribe(Bree.PubSub, topic(a.id))

    try do
      wait(a)
    after
      Phoenix.PubSub.unsubscribe(Bree.PubSub, topic(a.id))
    end
  end

  defp wait(a) do
    case Repo.with_org(a.org_id, fn -> Repo.get!(Approval, a.id) end) do
      %Approval{status: "pending"} = current ->
        left = DateTime.diff(current.expires_at, DateTime.utc_now(), :millisecond)

        if left <= 0 do
          expire(a.org_id, a.id)
          Repo.with_org(a.org_id, fn -> Repo.get!(Approval, a.id) end)
        else
          receive do
            {:approval_closed, id, _} when id == a.id -> wait(a)
          after
            min(left, poll_ms()) -> wait(a)
          end
        end

      closed ->
        closed
    end
  end

  @doc false
  def poll_ms, do: config(:poll_ms, 3_000)

  ## Endings

  @doc "Expires the approvals nobody decided in time, in every organization. Run by the sweep."
  def expire_due do
    now = DateTime.utc_now()

    due =
      Repo.system(fn ->
        Repo.all(
          from a in Approval,
            where: a.status == "pending" and a.expires_at <= ^now,
            select: {a.org_id, a.id},
            limit: 500
        )
      end)

    for {org_id, id} <- due, do: expire(org_id, id)
    :ok
  end

  @doc false
  def expire(org_id, id) do
    Repo.with_org(org_id, fn ->
      Repo.transact(fn ->
        with {:ok, %Approval{status: "pending"} = a} <- locked(org_id, id),
             true <- DateTime.compare(a.expires_at, DateTime.utc_now()) != :gt do
          a = close!(a, "expired")
          k = kind(a)
          if function_exported?(k, :expired, 1), do: k.expired(a)
          {:ok, a}
        else
          _ -> {:ok, nil}
        end
      end)
    end)
  end

  @doc "Ends a task's pending approvals, when the task ends."
  def task_ended(org_id, task_id) do
    Repo.with_org(org_id, fn ->
      for a <-
            Repo.all(
              from a in Approval,
                where: a.task_id == ^task_id and a.status == "pending",
                lock: "FOR UPDATE"
            ),
          do: close!(a, "ended")
    end)

    :ok
  end

  ## Reading

  @doc """
  Approvals the caller may see, newest first: every one for an owner; for
  anyone else, those for them, outside connected apps' conversations. Filters: `status` (`all` for every status;
  pending by default), `kind`, `task`, `conversation`, `agent`.
  """
  def list(%Scope{org: org, principal: principal}, filters \\ %{}) do
    Repo.with_org(org.id, fn ->
      from(a in Approval, where: a.org_id == ^org.id, order_by: [desc: a.inserted_at], limit: 100)
      |> visible(principal)
      |> filter(:status, Map.get(filters, "status", "pending"))
      |> filter(:kind, filters["kind"])
      |> filter(:task_id, filters["task"])
      |> filter(:conversation_id, filters["conversation"])
      |> filter(:agent_id, filters["agent"])
      |> Repo.all()
    end)
  end

  defp filter(q, _field, nil), do: q
  defp filter(q, :status, "all"), do: q

  defp filter(q, field, value) when field in [:task_id, :conversation_id, :agent_id] do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> where(q, [a], field(a, ^field) == ^id)
      :error -> where(q, false)
    end
  end

  defp filter(q, field, value), do: where(q, [a], field(a, ^field) == ^value)

  defp visible(q, %Principal{role: "owner"}), do: q

  defp visible(q, %Principal{id: id}) do
    where(
      q,
      [a],
      a.principal_id == ^id and
        (is_nil(a.conversation_id) or a.conversation_id not in subquery(app_conversations()))
    )
  end

  @doc "One approval the caller may see."
  def get(%Scope{org: org, principal: principal}, id) do
    Repo.with_org(org.id, fn ->
      with {:ok, id} <- Ecto.UUID.cast(id || ""),
           %Approval{} = a <-
             from(a in Approval, where: a.id == ^id and a.org_id == ^org.id)
             |> visible(principal)
             |> Repo.one() do
        {:ok, a}
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  @doc "The approvals of an app's conversation that are for one person, as the app reads them."
  def list_for_app(org_id, conversation_id, principal_id, filters \\ %{}) do
    Repo.with_org(org_id, fn ->
      for_app(org_id, conversation_id, principal_id)
      |> order_by(desc: :inserted_at)
      |> limit(100)
      |> filter(:status, Map.get(filters, "status", "pending"))
      |> Repo.all()
    end)
  end

  @doc "One of them."
  def get_for_app(org_id, conversation_id, principal_id, id) do
    Repo.with_org(org_id, fn ->
      with {:ok, id} <- Ecto.UUID.cast(id || ""),
           %Approval{} = a <-
             for_app(org_id, conversation_id, principal_id)
             |> where(id: ^id)
             |> Repo.one() do
        {:ok, a}
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp for_app(org_id, conversation_id, principal_id),
    do:
      from(a in Approval,
        where:
          a.org_id == ^org_id and a.conversation_id == ^conversation_id and
            a.principal_id == ^principal_id
      )

  @doc """
  An approval as the API shows it to `principal`. What a connected app's
  conversation asked is withheld: that it was asked and decided shows, the
  call's arguments and what surrounded it don't (ADR 0039).
  """
  def view(%Approval{} = a, %Principal{} = principal) do
    shown = view_for_app(a, principal)

    if app_conversation?(a),
      do: %{
        shown
        | summary: "",
          details: nil,
          context: nil,
          withheld: true,
          may_decide: false,
          options: []
      },
      else: shown
  end

  @doc "An approval as the app's own person sees it, in full."
  def view_for_app(%Approval{} = a, %Principal{} = principal) do
    names = names([a.principal_id, a.decided_by_id])
    pending? = still_pending(a) == :ok
    k = kind(a)

    %{
      id: a.id,
      kind: a.kind,
      status: if(a.status == "pending" and not pending?, do: "expired", else: a.status),
      title: a.title,
      summary: a.summary,
      details: a.details,
      context: a.context,
      withheld: false,
      agent_id: a.agent_id,
      task_id: a.task_id,
      conversation_id: a.conversation_id,
      subject_id: a.subject_id,
      for: names[a.principal_id],
      deciders: a.deciders,
      may_decide: pending? and (k.options(a, principal) != [] or k.may_decline?(a, principal)),
      options: if(pending?, do: k.options(a, principal), else: []),
      decision: a.decision,
      decided_by: names[a.decided_by_id],
      decided_at: a.decided_at,
      expires_at: a.expires_at,
      created_at: a.inserted_at
    }
  end

  defp names(ids) do
    ids = Enum.reject(ids, &is_nil/1)

    Repo.all(from p in Principal, where: p.id in ^ids, select: {p.id, p.name})
    |> Map.new()
  end

  defp activity(a, by \\ nil),
    do: %{
      approval_id: a.id,
      approval_kind: a.kind,
      title: a.title,
      status: a.status,
      decision: a.decision,
      agent_id: a.agent_id,
      task_id: a.task_id,
      by: by && by.name
    }

  defp config(key, default),
    do: Application.get_env(:bree, __MODULE__, []) |> Keyword.get(key, default)
end
