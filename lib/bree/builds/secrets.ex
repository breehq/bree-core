defmodule Bree.Builds.Secrets do
  @moduledoc """
  The secrets a build may use (ADR 0025), sent with its request to the
  builder, which keeps them in memory for the build alone:

    * `versions`: every secret its steps may mount, by name, for their keys;
    * `mounts`: the values of those it receives, when it's trusted or an
      owner approved them for its environment;
    * `credentials`: what the executor's egress proxy adds, per host;
    * `registries`: what the builder pulls service images with.

  Each release is audited against the build's principal.
  """
  require Logger
  alias Bree.{Audit, Secrets}
  alias Bree.Builds.Build
  alias Bree.Secrets.Grant

  def for_build(%Build{} = build, repo_path, trusted) do
    approved = approved(build)
    own = Secrets.own_for_org(build.org_id)
    may = fn s, use -> Grant.allows?(s.grant, use, repo_path, trusted or s.name in approved) end

    versions =
      for s <- own,
          Grant.allows?(s.grant, :mount, repo_path, true),
          into: %{},
          do: {s.name, s.version}

    granted = fn use ->
      for s <- own, may.(s, use), do: {s, value(s)}
    end

    mounts =
      for {s, value} <- granted.(:mount),
          value != nil,
          do: %{name: s.name, version: s.version, value: Base.encode64(value)}

    credentials =
      for {s, value} <- granted.(:egress), value != nil, header?(s, value) do
        {header, v} = Grant.header(s.grant["egress"], value)

        %{
          name: s.name,
          version: s.version,
          hosts: s.grant["egress"]["hosts"],
          header: header,
          value: v,
          secret: value
        }
      end

    registries =
      for {s, value} <- granted.(:images),
          value != nil,
          registry <- s.grant["images"]["registries"] do
        %{
          name: s.name,
          registry: registry,
          username: s.grant["images"]["username"],
          password: value
        }
      end

    released = %{
      mounts: Enum.map(mounts, &"#{&1.name}@#{&1.version}"),
      credentials: Enum.map(credentials, &"#{&1.name}@#{&1.version}"),
      registries: registries |> Enum.map(&"#{&1.name}@#{&1.registry}") |> Enum.uniq()
    }

    if Enum.any?(Map.values(released), &(&1 != [])) do
      Audit.record!(build.org_id, "build.secrets_released",
        principal_id: build.principal_id,
        subject: build,
        data: Map.put(released, :trusted, trusted)
      )
    end

    %{versions: versions, mounts: mounts, credentials: credentials, registries: registries}
  end

  @doc """
  The secrets the build's grants would give a trusted build but that it
  didn't receive: what an owner can approve for its environment.
  """
  def withheld(%Build{} = build, repo_path, trusted) do
    if trusted do
      []
    else
      approved = approved(build)

      for s <- Secrets.own_for_org(build.org_id),
          s.name not in approved,
          use <- [:mount, :egress, :images],
          Grant.allows?(s.grant, use, repo_path, true),
          not Grant.allows?(s.grant, use, repo_path, false),
          uniq: true,
          do: s.name
    end
  end

  defp approved(build),
    do: Bree.Builds.approved_secrets(build.org_id, build.repository_id, build.environment)

  defp value(secret) do
    case Secrets.reveal(secret.org_id, secret.name) do
      {:ok, value, _} ->
        value

      {:error, reason} ->
        Logger.error("secret #{secret.name} isn't available to builds: #{reason}",
          org_id: secret.org_id
        )

        nil
    end
  end

  defp header?(secret, value) do
    case Grant.header_problem(value) do
      nil ->
        true

      problem ->
        Logger.error("secret #{secret.name} isn't sent at egress: #{problem}",
          org_id: secret.org_id
        )

        false
    end
  end
end
