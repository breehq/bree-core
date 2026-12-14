defmodule Bree.Tools.Network.NetworkPolicy do
  @moduledoc false
  @behaviour Bree.Tools.Tool

  @impl true
  def name, do: "network_policy"

  @impl true
  def description,
    do:
      "Network policy: the hosts your sandbox may reach, on which ports and how (inspect: HTTPS checked by Bree's gateway; " <>
        "passthrough: TLS passed through; http: cleartext), and why each is allowed. A host that isn't listed " <>
        "doesn't resolve: \"could not resolve host\" means it's closed, not down. Also says whether you may ask a person for more."

  @impl true
  def input_schema, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def catalog,
    do: %{
      section: :network,
      when: "When a host doesn't resolve or a download fails, before asking for access.",
      keywords: [
        "internet",
        "hosts",
        "dns",
        "could not resolve host",
        "firewall",
        "egress",
        "allowlist",
        "download",
        "blocked"
      ],
      cli: ["bree network effective <task>"],
      api: ["GET /api/v0/tasks/:id/network"]
    }

  @impl true
  def agents, do: [:front, :task, :run]

  @impl true
  def call(ctx, _args), do: Bree.Network.effective(ctx.agent)
end
