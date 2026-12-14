defmodule Bree.Extensions do
  @moduledoc """
  Organizations' extensions (ADR 0030): registering a version, approving what
  it needs, activating it, pausing, and what owners inspect: workflow instances,
  deliveries, parked workflow instances, and what an extension holds against
  its ceilings (ADR 0034).

  Approval is by an owner, of an exact version. Nothing here is reachable by
  an agent's identity: the API routes that call these require a person's
  token, and no MCP tool calls them.
  """

  require Logger
  import Ecto.Query
  alias Bree.{Audit, Repo, Scope}
  alias Bree.Accounts.Principal

  alias Bree.Extensions.{
    WorkflowInstance,
    Delivery,
    Extension,
    Manifest,
    Subscription,
    Version,
    Worker
  }

  @doc "Whether workers registered by URL are enabled on this install (development and tests)."
  def url_workers?, do: Application.get_env(:bree, __MODULE__, [])[:url_workers] == true

  @doc """
  Registers the worker at `url` as a new version of the extension it says it
  is, for an owner. `secret` is what the worker was started with to verify
  the core's signatures. It's described, its manifest validated, and the version
  left pending approval. Returns `{:ok, version, new_permissions}`, where
  `new_permissions` is what an owner must approve beyond the active version.
  Registering the same worker with the same manifest again returns the same
  version.
  """
  def register_url(scope, url, secret)

  def register_url(%Scope{principal: %{role: "owner"}} = scope, url, secret)
      when is_binary(url) and is_binary(secret) do
    with :ok <- if(url_workers?(), do: :ok, else: {:error, :url_workers_disabled}),
         :ok <- valid_url(url),
         :ok <-
           if(byte_size(secret) >= 32,
             do: :ok,
             else: {:error, "the worker's secret must be at least 32 bytes"}
           ),
         {:ok, raw} <- Worker.describe(url, secret),
         {:ok, manifest} <- Manifest.parse(raw) do
      digest = "url:" <> sha256(url <> "\n" <> canonical(manifest))
      store_version(scope, manifest, digest, "url", url, secret)
    end
  end

  def register_url(_scope, _url, _secret), do: {:error, :not_an_owner}

  @doc "A new secret for a worker to verify the core's signatures with."
  def new_worker_secret, do: :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

  defp valid_url(url) do
    case URI.parse(url) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "" -> :ok
      _ -> {:error, "#{url} isn't an http(s) URL"}
    end
  end

  defp store_version(%Scope{org: org, principal: owner}, manifest, digest, origin, url, secret) do
    Repo.transact(fn ->
      extension = ensure_extension(org.id, manifest["name"])
      active = active_version(extension)

      version =
        case Repo.get_by(Version, extension_id: extension.id, digest: digest) do
          nil ->
            id = UUIDv7.generate()

            Repo.insert!(%Version{
              id: id,
              org_id: org.id,
              extension_id: extension.id,
              digest: digest,
              origin: origin,
              worker_url: url,
              worker_secret:
                secret && Bree.Secrets.seal(org.id, "extension_worker:" <> id, secret),
              manifest: manifest,
              permissions: manifest["permissions"],
              status: "pending",
              registered_by_id: owner.id
            })

          %Version{status: "declined"} = v ->
            Repo.update!(Ecto.Changeset.change(v, status: "pending"))

          v ->
            v
        end

      Audit.record!(org.id, "extension.registered",
        principal_id: owner.id,
        subject: version,
        data: %{extension: extension.name, digest: digest, origin: origin}
      )

      new = Manifest.new_approval(version.manifest, active && active.manifest)
      {:ok, {version, new}}
    end)
    |> case do
      {:ok, {version, new}} ->
        if version.status == "pending", do: Bree.Extensions.Approvals.request(version, new)
        {:ok, version, new}

      error ->
        error
    end
  end

  @doc false
  def ensure_extension(org_id, name) do
    case Repo.get_by(Extension, org_id: org_id, name: name) do
      %Extension{} = e ->
        e

      nil ->
        principal =
          Repo.insert!(%Principal{
            org_id: org_id,
            kind: "extension",
            handle: "ext-" <> name,
            name: name
          })

        Repo.insert!(%Extension{org_id: org_id, name: name, principal_id: principal.id})
    end
  end

  @doc """
  Approves a pending version, or a superseded one to roll back to, and makes
  it the extension's active one, for an owner. The approval covers exactly
  this version's permissions. A version Bree built goes live once its worker
  is ready: one whose worker was retired or deleted gets a new one, and stays
  pending, approved, until it's ready.
  """
  def approve(%Scope{principal: %{role: "owner", kind: "human"} = owner, org: org}, version_id) do
    Repo.transact(fn ->
      with {:ok, id} <- Ecto.UUID.cast(version_id),
           %Version{} = found <- Repo.get(Version, id) do
        # One decision at a time per extension: the row lock orders them.
        Repo.one!(from e in Extension, where: e.id == ^found.extension_id, lock: "FOR UPDATE")
        approve_locked(Repo.get!(Version, id), owner, org)
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  def approve(_scope, _version_id), do: {:error, :not_an_owner}

  # Pending versions, and superseded ones (to roll back), can be approved.
  defp approve_locked(v, owner, org) do
    case v do
      %Version{status: status} = v when status in ["pending", "superseded"] ->
        v = Repo.update!(Ecto.Changeset.change(v, approved_by_id: owner.id, approved_at: now()))

        Audit.record!(org.id, "extension.approved",
          principal_id: owner.id,
          subject: v,
          data: %{
            digest: v.digest,
            approved: Enum.map(Manifest.approval(v.manifest), &Tuple.to_list/1)
          }
        )

        Bree.Extensions.Approvals.closed(v, "approved", owner.id)

        case Bree.Extensions.Hosting.ensure_worker(v) do
          :ready ->
            activate(v)

          :starting ->
            Logger.info("extension version approved; it goes live once its worker is ready",
              org_id: v.org_id,
              version: v.digest
            )

            {:ok, Repo.update!(Ecto.Changeset.change(v, status: "pending"))}
        end

      %Version{status: status} ->
        {:error, {:not_pending, status}}
    end
  end

  @doc """
  Makes a version Bree built live without an owner, as a merge by a member
  allows when it upgrades a live version and needs nothing that version
  wasn't approved for. An install, or anything else, stays pending for an
  owner.
  """
  def deploy_merged(%Version{merged_by_id: merged_by} = version) when is_binary(merged_by) do
    Repo.transact(fn ->
      Repo.one!(from e in Extension, where: e.id == ^version.extension_id, lock: "FOR UPDATE")
      v = Repo.get!(Version, version.id)
      extension = Repo.get!(Extension, v.extension_id)
      active = active_version(extension)

      cond do
        v.status != "pending" ->
          {:error, {:not_pending, v.status}}

        active == nil ->
          {:error, :needs_approval}

        Manifest.new_approval(v.manifest, active && active.manifest) != [] ->
          {:error, :needs_approval}

        true ->
          Audit.record!(v.org_id, "extension.merged_live",
            principal_id: merged_by,
            subject: v,
            data: %{digest: v.digest, previous: active && active.digest}
          )

          Bree.Extensions.Approvals.closed(v, "merged_live", merged_by)
          activate(v)
      end
    end)
  end

  @doc "Makes a version an owner approved live, once its worker is ready."
  def activate_approved(%Version{} = version) do
    Repo.transact(fn ->
      Repo.one!(from e in Extension, where: e.id == ^version.extension_id, lock: "FOR UPDATE")

      case Repo.get!(Version, version.id) do
        %Version{status: "pending", approved_by_id: owner} = v when is_binary(owner) ->
          activate(v)

        %Version{status: status} ->
          {:error, {:not_pending, status}}
      end
    end)
  end

  @doc "Declines a pending version, for an owner."
  def decline(%Scope{principal: %{role: "owner", kind: "human"} = owner, org: org}, version_id) do
    case uuid(version_id) && Repo.get(Version, version_id) do
      %Version{status: "pending"} = v ->
        v = Repo.update!(Ecto.Changeset.change(v, status: "declined"))
        Audit.record!(org.id, "extension.declined", principal_id: owner.id, subject: v)
        Bree.Extensions.Approvals.closed(v, "declined", owner.id)
        {:ok, v}

      %Version{status: status} ->
        {:error, {:not_pending, status}}

      _ ->
        {:error, :not_found}
    end
  end

  def decline(_scope, _version_id), do: {:error, :not_an_owner}

  # Within the caller's transaction: the version becomes active, its
  # subscriptions replace the previous version's, and the router sees them
  # for events it hasn't routed yet.
  defp activate(%Version{} = v) do
    extension = Repo.get!(Extension, v.extension_id)

    # The approved version replaces the active one, and older pending
    # versions (and their buttons) can't be approved any more.
    replaced =
      Repo.all(
        from o in Version,
          where: o.extension_id == ^v.extension_id and o.status == "pending" and o.id != ^v.id
      )

    for o <- replaced, do: Bree.Extensions.Approvals.closed(o, "superseded", nil)

    Repo.update_all(
      from(o in Version,
        where:
          o.extension_id == ^v.extension_id and o.status in ["active", "pending"] and
            o.id != ^v.id
      ),
      set: [status: "superseded", updated_at: now()]
    )

    Repo.delete_all(from s in Subscription, where: s.extension_id == ^v.extension_id)

    rows =
      for instance <- v.manifest["workflow_instances"], s <- instance["subscriptions"] do
        %{
          id: UUIDv7.generate(),
          org_id: v.org_id,
          extension_id: v.extension_id,
          version_id: v.id,
          subscription: s["id"],
          workflow_instance_type: instance["type"],
          source: s["source"],
          type: s["type"],
          actions: s["actions"],
          connector: s["connector"],
          where: s["where"],
          key: s["key"],
          start: s["start"],
          non_members: s["non_members"]
        }
      end

    Repo.insert_all(Subscription, rows)
    v = Repo.update!(Ecto.Changeset.change(v, status: "active"))

    extension =
      Repo.update!(
        Ecto.Changeset.change(extension,
          active_version_id: v.id,
          status: "active",
          paused_reason: nil
        )
      )

    Bree.Extensions.Schedules.sync(extension, v)
    Bree.Extensions.Feed.live(extension, v)

    Logger.info("extension #{extension.name} is live",
      org_id: v.org_id,
      extension: extension.name,
      version: v.digest
    )

    {:ok, v}
  end

  @doc "Pauses an extension: nothing is delivered to it until it's resumed."
  def pause(
        %Scope{principal: %{role: "owner"} = owner, org: org},
        name,
        reason \\ "paused by an owner"
      ) do
    with %Extension{} = e <- Repo.get_by(Extension, org_id: org.id, name: name) do
      e = Repo.update!(Ecto.Changeset.change(e, status: "paused", paused_reason: reason))

      Audit.record!(org.id, "extension.paused",
        principal_id: owner.id,
        subject: e,
        data: %{reason: reason}
      )

      {:ok, e}
    else
      nil -> {:error, :not_found}
    end
  end

  @doc "Resumes a paused extension, and its workflow instances' queued deliveries."
  def resume(%Scope{principal: %{role: "owner"} = owner, org: org}, name) do
    with %Extension{} = e <- Repo.get_by(Extension, org_id: org.id, name: name) do
      e = Repo.update!(Ecto.Changeset.change(e, status: "active", paused_reason: nil))
      Audit.record!(org.id, "extension.resumed", principal_id: owner.id, subject: e)
      Bree.Extensions.Deliveries.wake_extension(e)
      {:ok, e}
    else
      nil -> {:error, :not_found}
    end
  end

  @doc "The organization's extension settings (ADR 0034), its defaults when unset."
  def settings(org_id) do
    Repo.with_org(org_id, fn -> Repo.get(Bree.Extensions.Settings, org_id) end) ||
      %Bree.Extensions.Settings{org_id: org_id}
  end

  @doc "The organization's extension settings in effect."
  def settings_in_effect(org_id),
    do: org_id |> settings() |> Bree.Extensions.Settings.effective()

  @doc "Changes the organization's extension settings, for an owner. A nil value restores the default."
  def put_settings(%Scope{org: org, principal: %{role: "owner"} = principal}, attrs) do
    Repo.with_org(org.id, fn ->
      changeset = Bree.Extensions.Settings.changeset(settings(org.id), attrs)

      save =
        if Ecto.get_meta(changeset.data, :state) == :loaded,
          do: &Repo.update/1,
          else: &Repo.insert/1

      with {:ok, saved} <- save.(changeset) do
        Audit.record!(org.id, "extension.settings_changed",
          principal_id: principal.id,
          data: %{
            idle_expiry_days: saved.idle_expiry_days,
            effective: Bree.Extensions.Settings.effective(saved)
          }
        )

        Logger.info("extension settings changed", org_id: org.id, principal_id: principal.id)
        {:ok, saved}
      end
    end)
  end

  def put_settings(_scope, _attrs), do: {:error, :not_an_owner}

  @doc """
  What the extension holds (ADR 0034): its workflow instances by status, the
  bytes of state its live ones hold, the largest and the one idle longest,
  its ceilings and how close it is to them, and each type's idle period.
  """
  def usage(%Extension{} = e) do
    alias Bree.Extensions.{Idle, Limits}

    by_status =
      Repo.all(
        from a in WorkflowInstance,
          where: a.extension_id == ^e.id and a.created == true,
          group_by: a.status,
          select: {a.status, count(a.id)}
      )
      |> Map.new()

    largest =
      Repo.one(
        from a in WorkflowInstance,
          where: a.extension_id == ^e.id and a.status != "done",
          order_by: [desc: a.state_bytes],
          limit: 1
      )

    totals = Limits.usage(e)
    limits = Limits.effective(e)
    version = active_version(e)

    %{
      workflow_instances: Map.new(WorkflowInstance.statuses(), &{&1, by_status[&1] || 0}),
      live: totals.live,
      state_bytes: totals.state_bytes,
      largest:
        largest &&
          %{
            id: largest.id,
            type: largest.type,
            key: largest.key,
            state_bytes: largest.state_bytes
          },
      oldest_idle:
        case Idle.oldest(e) do
          nil -> nil
          a -> %{id: a.id, type: a.type, key: a.key, idle_since: a.last_delivery_at}
        end,
      level: Limits.level(totals, limits),
      limits:
        Map.put(limits, :defaults, %{
          max_workflow_instances: is_nil(e.max_workflow_instances),
          max_state_bytes: is_nil(e.max_state_bytes)
        }),
      idle_expiry:
        if(version,
          do: Idle.periods(version, settings_in_effect(e.org_id).idle_expiry_days),
          else: []
        )
    }
  end

  @doc "The organization's extensions, with their active versions."
  def list(%Scope{org: org}) do
    Repo.all(from e in Extension, where: e.org_id == ^org.id, order_by: e.name)
    |> Enum.map(fn e -> %{extension: e, version: active_version(e)} end)
  end

  @doc "One extension by name."
  def get(%Scope{org: org}, name), do: Repo.get_by(Extension, org_id: org.id, name: name)

  @doc "An extension's versions, newest first."
  def versions(%Extension{id: id}),
    do: Repo.all(from v in Version, where: v.extension_id == ^id, order_by: [desc: v.inserted_at])

  @doc "The extension's active version, or nil."
  def active_version(%Extension{active_version_id: nil}), do: nil
  def active_version(%Extension{active_version_id: id}), do: Repo.get(Version, id)

  @doc "The extension's workflow instances, filtered by `status` and `type`."
  def workflow_instances(%Extension{id: id}, filters \\ %{}) do
    from(a in WorkflowInstance,
      where: a.extension_id == ^id and a.created == true,
      order_by: [desc: a.updated_at],
      limit: 200
    )
    |> filter(:status, filters[:status])
    |> filter(:type, filters[:type])
    |> Repo.all()
  end

  @doc "A workflow instance's recent deliveries, newest first."
  def deliveries(%WorkflowInstance{id: id}, limit \\ 50),
    do:
      Repo.all(
        from d in Delivery,
          where: d.workflow_instance_id == ^id,
          order_by: [desc: d.position],
          limit: ^limit
      )

  @doc """
  For an owner: a parked workflow instance goes on. With `skip: true`, the delivery it
  stopped at is skipped; otherwise it's tried again.
  """
  def unpark(scope, workflow_instance_id, opts \\ [])

  def unpark(%Scope{principal: %{role: "owner"} = owner, org: org}, workflow_instance_id, opts) do
    Repo.transact(fn ->
      case uuid(workflow_instance_id) && Repo.get(WorkflowInstance, workflow_instance_id) do
        %WorkflowInstance{status: "parked"} = instance ->
          head =
            Repo.one(
              from d in Delivery,
                where: d.workflow_instance_id == ^instance.id and d.status == "pending",
                order_by: d.position,
                limit: 1
            )

          if head && opts[:skip] do
            Repo.update!(Ecto.Changeset.change(head, status: "skipped", finished_at: now()))
          end

          if head && !opts[:skip] do
            Repo.update!(Ecto.Changeset.change(head, attempts: 0, available_at: Bree.Clock.now()))
          end

          instance =
            Repo.update!(
              Ecto.Changeset.change(instance,
                status: "active",
                parked_reason: nil,
                parked_at: nil,
                last_delivery_at: Bree.Clock.now()
              )
            )

          Audit.record!(org.id, "extension.workflow_instance_unparked",
            principal_id: owner.id,
            subject: instance,
            data: %{skipped: opts[:skip] == true, delivery: head && head.id}
          )

          Bree.Extensions.Deliveries.wake(instance)
          {:ok, instance}

        %WorkflowInstance{} ->
          {:error, :not_parked}

        _ ->
          {:error, :not_found}
      end
    end)
  end

  def unpark(_scope, _instance_id, _opts), do: {:error, :not_an_owner}

  defp filter(q, _field, nil), do: q
  defp filter(q, field, value), do: where(q, [a], field(a, ^field) == ^value)

  @doc "A stable JSON encoding of a term, for digests."
  def canonical(term), do: term |> sort_keys() |> Jason.encode!()

  defp sort_keys(%{} = m),
    do: m |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(fn {k, v} -> [k, sort_keys(v)] end)

  defp sort_keys(l) when is_list(l), do: Enum.map(l, &sort_keys/1)
  defp sort_keys(v), do: v

  defp uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, _} -> true
      :error -> false
    end
  end

  defp sha256(s), do: :crypto.hash(:sha256, s) |> Base.encode16(case: :lower)
  defp now, do: DateTime.utc_now()
end
