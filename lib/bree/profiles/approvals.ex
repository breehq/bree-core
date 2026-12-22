defmodule Bree.Profiles.Approvals do
  @moduledoc """
  Agents asking for a version of one of the organization's profiles to be made
  active (ADR 0040), as approvals of kind `profile_activation` (ADR 0035).
  Only owners decide, as themselves. Activating or withdrawing the version any
  other way settles the approval.
  """
  @behaviour Bree.Approvals.Kind

  import Ecto.Query
  alias Bree.{Approvals, Audit, Profiles, Repo}
  alias Bree.Accounts.Principal
  alias Bree.Approvals.Approval
  alias Bree.Profiles.{Profile, Version}
  alias Bree.Tools.Context

  @doc "Records the calling agent's request and asks the owners. Returns what the agent is told."
  def request(%Context{principal: nil}, _name, _number, _move_open?),
    do: {:error, "nobody is directing your work right now, so there's no one to ask for"}

  def request(%Context{org: org} = ctx, name, number, move_open?) do
    Repo.with_org(org.id, fn ->
      Repo.transact(fn ->
        profile =
          Repo.one(
            from p in Profile,
              where: p.org_id == ^org.id and is_nil(p.app_id) and p.name == ^name,
              lock: "FOR UPDATE"
          )

        version =
          profile && Repo.get_by(Version, profile_id: profile.id, number: number)

        cond do
          version == nil ->
            {:error, "there's no version #{number} of a profile named #{name}"}

          version.withdrawn_at ->
            {:error, "version #{number} was withdrawn"}

          version.id == profile.active_version_id ->
            {:error, "version #{number} of #{name} is already active"}

          Approvals.pending_for("profile_activation", version.id) ->
            {:ok, "Activating it was asked already; it's waiting for an owner."}

          true ->
            ask(ctx, profile, version, move_open?)
        end
      end)
    end)
  end

  defp ask(%Context{org: org, agent: agent, principal: principal}, profile, version, move_open?) do
    approval =
      Approvals.create!(%{
        org_id: org.id,
        kind: "profile_activation",
        title: "Activate version #{version.number} of the #{profile.name} profile",
        summary: summary(profile, version, move_open?),
        details: %{
          "profile" => profile.name,
          "version" => version.number,
          "move_open" => move_open?
        },
        agent_id: agent.id,
        conversation_id: agent.conversation_id,
        principal_id: principal.id,
        subject_id: version.id,
        deciders: "owners"
      })

    Audit.record!(org.id, "profile.activation_requested",
      principal_id: principal.id,
      agent_id: agent.id,
      subject: approval,
      data: %{name: profile.name, version: version.number, move_open: move_open?}
    )

    {:ok, "Asked the owners to activate it. It isn't active until one of them approves."}
  end

  defp summary(profile, version, move_open?) do
    tools = if version.tools, do: Enum.join(version.tools, ", "), else: "all it would get"
    delegates = if version.delegates, do: "yes", else: "no"

    moving =
      if move_open?,
        do: "Open conversations move to it at their next message.",
        else: "Open conversations keep their version."

    Enum.join(
      [
        "Version " <> to_string(version.number) <> ", shown as " <> version.display_name <> ".",
        moving,
        "Delegates to tasks: " <> delegates <> ". Tools: " <> tools <> ".",
        "Model: " <> (version.model || "the default") <> ".",
        "Read all of it before approving: bree profiles show " <> profile.name
      ],
      "\n"
    )
  end

  @doc "Closes the version's pending approval once it's `approved` or `declined` some other way."
  def settled(%Version{id: id}, outcome, %Principal{} = by)
      when outcome in ~w(approved declined) do
    with %Approval{} = a <- Approvals.pending_for("profile_activation", id) do
      Approvals.close!(a, outcome, if(outcome == "approved", do: "approve"), by)
    end

    :ok
  end

  @impl true
  def options(_a, %Principal{role: "owner", kind: "human"}), do: ["approve"]
  def options(_a, _p), do: []

  @impl true
  def may_decline?(a, p), do: options(a, p) != []

  @impl true
  def decide(scope, %Approval{details: details} = a, {:approve, _}) do
    case Profiles.activate(scope, details["profile"], nil, details["version"],
           move_open: details["move_open"]
         ) do
      {:ok, _} -> {:ok, Repo.get!(Approval, a.id)}
      error -> error
    end
  end

  def decide(%{principal: %{role: "owner"} = owner, org: org}, a, :decline) do
    Audit.record!(org.id, "profile.activation_declined",
      principal_id: owner.id,
      subject: a,
      data: Map.take(a.details, ~w(profile version))
    )

    {:ok, Approvals.close!(a, "declined", nil, owner)}
  end

  def decide(_scope, _a, :decline), do: {:error, :not_an_owner}

  @impl true
  def recipients(%Approval{org_id: org_id}) do
    Repo.all(
      from p in Principal,
        where: p.org_id == ^org_id and p.role == "owner" and p.kind == "human",
        order_by: p.handle
    )
  end

  @impl true
  def prompt(%Approval{title: title, summary: summary}),
    do: "*" <> Approvals.Slack.esc(title) <> "*\n" <> Approvals.Slack.esc(summary)

  @impl true
  def option_label(_), do: "Approve"
end
