defmodule Bree.Extensions.Approvals do
  @moduledoc """
  Asking owners to approve what a version of an extension needs (ADR 0030),
  as an approval of kind `extension_version` (ADR 0035): a direct message in
  Slack to each owner who linked Slack, listing what it needs in the core's
  own words, with Approve and Decline. Only owners decide, as themselves.

  Once the version is decided (by a click, the CLI or the API) or replaced,
  the approval is closed and every copy says what happened, by whom and when,
  without its buttons. When no owner can be asked, the version keeps why
  (`approval_error`), the activity feed shows it and it's logged as an error.
  """
  @behaviour Bree.Approvals.Kind

  require Logger
  import Ecto.Query
  alias Bree.{Approvals, Audit, Repo}
  alias Bree.Accounts.Principal
  alias Bree.Approvals.{Approval, Message}
  alias Bree.Extensions.{Extension, Manifest, Version}
  alias Bree.Slack.Channels

  @doc """
  Asks the organization's owners to approve the pending version. `new` is
  what's new in it beyond the active version; empty when it needs approving
  as a whole.
  """
  def request(%Version{status: "pending"} = v, new) do
    ext = Repo.get!(Extension, v.extension_id)
    active = ext.active_version_id && Repo.get(Version, ext.active_version_id)
    text = text(ext, v, lines(v, active, new), new == [] or active == nil)

    approval =
      Approvals.pending_for("extension_version", v.id) ||
        Approvals.create!(
          %{
            org_id: v.org_id,
            kind: "extension_version",
            title:
              "#{ext.name} (an extension) asks to run version #{String.slice(v.digest, 0, 24)}",
            summary: text,
            details: %{"extension" => ext.name, "digest" => v.digest},
            subject_id: v.id,
            deciders: "owners"
          },
          ask: false
        )

    case Approvals.Slack.ask(%{approval | summary: text}, "owner") do
      {:ok, results} -> asked(v, ext, results)
      {:error, reason} -> unasked(v, ext, reason)
    end
  end

  def request(_version, _new), do: :ok

  defp lines(v, active, new) do
    label =
      Channels.labeler(
        v.org_id,
        Manifest.channels(v.permissions) ++ Manifest.channels(active && active.permissions)
      )

    if new == [],
      do: Manifest.approval(v.manifest, label),
      else: Manifest.new_approval(v.manifest, active && active.manifest, label)
  end

  defp text(ext, v, lines, whole?) do
    "*#{ext.name}* (an extension) wants to #{if whole?, do: "run with", else: "add"}:\n" <>
      Enum.map_join(lines, "\n", fn {area, detail} -> "• #{area}: #{detail}" end) <>
      "\nVersion #{String.slice(v.digest, 0, 24)}. Approve only if you trust what it does with these."
  end

  defp asked(v, ext, results) do
    if v.approval_error, do: Repo.update!(Ecto.Changeset.change(v, approval_error: nil))

    Audit.record!(v.org_id, "extension.approval_requested",
      subject: v,
      data: %{
        asked: for({o, :ok} <- results, do: o.handle),
        failed: for({o, {:error, e}} <- results, do: %{owner: o.handle, error: e})
      }
    )

    for {o, {:error, e}} <- results,
        do:
          Logger.error("asking #{o.handle} to approve #{ext.name} in Slack failed: #{e}",
            org_id: v.org_id,
            extension: ext.name,
            version_id: v.id,
            principal_id: o.id
          )

    Logger.info("asked owners to approve #{ext.name}",
      org_id: v.org_id,
      extension: ext.name,
      version_id: v.id
    )

    :ok
  end

  defp unasked(v, ext, reason) do
    v = Repo.update!(Ecto.Changeset.change(v, approval_error: reason))

    Audit.record!(v.org_id, "extension.approval_undelivered",
      subject: v,
      outcome: "error",
      data: %{reason: reason}
    )

    Logger.error(
      "no owner could be asked to approve #{ext.name} #{String.slice(v.digest, 0, 24)}: #{reason}",
      org_id: v.org_id,
      extension: ext.name,
      version_id: v.id
    )

    :ok
  end

  @doc """
  Who was asked to approve each of the versions, and why nobody was when
  nobody was: `%{version_id => %{asked: [handle], error: reason | nil}}`.
  """
  def status(versions) do
    ids = Enum.map(versions, & &1.id)

    asked =
      Repo.all(
        from m in Message,
          join: a in Approval,
          on: a.id == m.approval_id,
          join: p in Principal,
          on: p.id == m.principal_id,
          where: a.kind == "extension_version" and a.subject_id in ^ids,
          distinct: true,
          select: {a.subject_id, p.handle}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Map.new(versions, fn v ->
      {v.id, %{asked: Enum.sort(asked[v.id] || []), error: v.approval_error}}
    end)
  end

  @doc """
  The version's approval was settled: `approved`, `declined`, `superseded`
  (another version went live) or `merged_live`, by `principal_id` (or nil).
  Its approval is closed, in the caller's transaction, and every message
  that asked about it is edited to say so.
  """
  def closed(%Version{} = v, outcome, principal_id)
      when outcome in ~w(approved declined superseded merged_live) do
    case Approvals.pending_for("extension_version", v.id) do
      nil ->
        :ok

      a ->
        by = principal_id && Repo.get(Principal, principal_id)
        decision = if outcome == "approved", do: "approve"
        Approvals.close!(a, outcome, decision, by)
        :ok
    end
  end

  ## The approval kind

  @impl true
  def options(_a, %Principal{role: "owner", kind: "human"}), do: ["approve"]
  def options(_a, _p), do: []

  @impl true
  def may_decline?(_a, p), do: options(nil, p) != []

  @impl true
  def decide(scope, %Approval{subject_id: version_id} = a, decision) do
    result =
      case decision do
        {:approve, _} -> Bree.Extensions.approve(scope, version_id)
        :decline -> Bree.Extensions.decline(scope, version_id)
      end

    case result do
      {:ok, _} -> {:ok, Repo.get!(Approval, a.id)}
      error -> error
    end
  end

  @impl true
  def recipients(%Approval{org_id: org_id}) do
    Repo.all(
      from p in Principal,
        where: p.org_id == ^org_id and p.role == "owner" and p.kind == "human",
        order_by: p.handle
    )
  end

  @impl true
  def prompt(%Approval{summary: summary}), do: summary

  @impl true
  def option_label(_), do: "Approve"

  @impl true
  def outcome_text(%Approval{status: status, details: d} = a, by, at) do
    when_ = Approvals.Slack.when_text(at)
    who = if by, do: " by *#{by}*", else: ""

    case status do
      "approved" ->
        case Repo.get(Version, a.subject_id) do
          %Version{status: "pending"} ->
            "Approved#{who} #{when_}. It goes live once its worker is ready."

          _ ->
            "Approved#{who} #{when_}. It's live."
        end

      "declined" ->
        "Declined#{who} #{when_}. It won't run."

      "superseded" ->
        "No longer waiting: another version of *#{d["extension"]}* went live #{when_}."

      "merged_live" ->
        "Went live #{when_} without an approval: it asks for nothing new."
    end
  end

  @impl true
  def click_reply(_a, {:ok, _}), do: nil

  def click_reply(%Approval{subject_id: id}, {:error, {:not_pending, _}}),
    do: "That version is already #{Repo.get!(Version, id).status}."

  def click_reply(_a, {:error, e}) when e in [:unlinked, :forbidden, :not_an_owner],
    do: "Only an owner can decide this, as themselves."

  def click_reply(_a, {:error, e}), do: "That didn't work: #{inspect(e)}"
end
