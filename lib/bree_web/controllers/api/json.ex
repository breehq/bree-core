defmodule BreeWeb.Api.JSON do
  @moduledoc "How API resources are rendered."

  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Agents.{Agent, Event, Run}
  alias Bree.Auth.UserSession
  alias Bree.Invitations.Invitation
  alias Bree.People.User
  alias Bree.Conversations.{Conversation, Message}
  alias Bree.Tasks.Task

  def render(%Conversation{} = c) do
    %{
      id: c.id,
      title: c.title,
      created_at: c.inserted_at,
      front_agent: if(match?(%Agent{}, c.front_agent), do: render(c.front_agent))
    }
  end

  def render(%Agent{} = a),
    do: %{
      id: a.id,
      kind: a.kind,
      harness: a.harness,
      status: a.status,
      error: a.last_error,
      last_seq: a.event_cursor
    }

  def render(%Task{} = t),
    do: %{
      id: t.id,
      title: t.title,
      status: t.status,
      conversation_id: t.conversation_id,
      repository_id: t.repository_id,
      environment: t.environment,
      branch: t.branch,
      pull_request: t.pull_request && %{number: t.pull_request, url: t.pull_request_url},
      created_at: t.inserted_at
    }

  def render(%Run{} = r) do
    [run] = runs([r])
    run
  end

  def render(%Message{} = m),
    do:
      Map.take(m, [
        :id,
        :agent_id,
        :conversation_id,
        :principal_id,
        :source,
        :body,
        :status,
        :run_id,
        :error,
        :inserted_at
      ])

  def render(%Event{} = e),
    do: %{seq: e.seq, type: e.type, run_id: e.run_id, at: e.inserted_at, event: e.payload}

  def render(%User{} = u), do: %{id: u.id, name: u.name}

  def render(%Principal{} = p), do: Map.take(p, [:id, :handle, :name, :role, :kind])

  def render(%Invitation{} = i),
    do: Map.take(i, [:id, :email, :role, :status, :expires_at, :inserted_at])

  def render(%UserSession{} = s),
    do: %{
      id: s.id,
      client: s.client_label,
      scopes: s.scopes,
      created_at: s.inserted_at,
      last_used_at: s.last_used_at,
      expires_at: s.refresh_expires_at,
      revoked: s.revoked_at != nil
    }

  def render(%Organization{} = o), do: Map.take(o, [:id, :slug, :name])

  def render(%Bree.Builds.Build{} = b),
    do:
      Map.take(b, [
        :id,
        :environment,
        :principal_id,
        :tree,
        :repository_id,
        :ref,
        :commit,
        :status,
        :steps,
        :image,
        :template,
        :warm_tag,
        :error,
        :inserted_at,
        :finished_at,
        :options
      ])

  def render(%Bree.Git.Connection{} = c),
    do: Map.take(c, [:id, :provider, :host, :external_id, :account, :status, :inserted_at])

  def render(%Bree.Git.Repository{} = r),
    do:
      Map.take(r, [
        :id,
        :provider,
        :host,
        :path,
        :default_branch,
        :push_branches,
        :status,
        :connection_id,
        :inserted_at
      ])

  def render(%Bree.Secrets.Secret{} = s),
    do: %{provider: s.name, kind: s.kind, set_by: s.set_by_id, updated_at: s.updated_at}

  @doc "Runs, each with the profile and version it ran on (ADR 0040)."
  def runs(runs) do
    labels = Bree.Profiles.labels(Enum.map(runs, & &1.profile_version_id))

    for r <- runs do
      r
      |> Map.take([:id, :agent_id, :status, :stop_reason, :error, :started_at, :ended_at])
      |> Map.merge(labels[r.profile_version_id])
    end
  end

  @doc "An organization as seen by one of its members."
  def membership({%Organization{} = org, %Principal{} = p}),
    do: Map.merge(render(org), %{role: p.role, handle: p.handle})

  def errors(%Ecto.Changeset{} = cs) do
    Ecto.Changeset.traverse_errors(cs, fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {k, v}, acc -> String.replace(acc, "%{#{k}}", to_string(v)) end)
    end)
  end
end
