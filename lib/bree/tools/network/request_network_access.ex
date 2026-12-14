defmodule Bree.Tools.Network.RequestNetworkAccess do
  @moduledoc false
  @behaviour Bree.Tools.Tool

  @impl true
  def name, do: "request_network_access"

  @impl true
  def description,
    do:
      "Network access request: asks a person to let your sandbox reach hosts it can't now. Ask only for what the work needs, " <>
        "after checking network_policy: exact hosts (a wildcard such as *.example.com only when you must), " <>
        "and a reason that says what you're doing and why it needs them. The people deciding see your reason and " <>
        "what you've been doing. You get a message with the decision; nothing opens before then."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "hosts" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "Host names, such as api.example.com, at most 16"
        },
        "ports" => %{
          "type" => "array",
          "items" => %{"type" => "integer"},
          "description" => "Ports; 443 by default (80 for http)"
        },
        "mode" => %{
          "type" => "string",
          "enum" => Bree.Network.Allow.modes(),
          "description" =>
            "inspect (default): HTTPS through Bree's gateway; passthrough: TLS the gateway doesn't decrypt, for clients that pin certificates or tunnel inside TLS; http: cleartext"
        },
        "reason" => %{
          "type" => "string",
          "description" => "What you're doing and why it needs these hosts"
        }
      },
      "required" => ["hosts", "reason"]
    }

  @impl true
  def catalog,
    do: %{
      section: :network,
      when: "When the work needs a host your sandbox can't reach.",
      keywords: [
        "internet",
        "hosts",
        "allow",
        "open",
        "access",
        "blocked",
        "download",
        "permission"
      ],
      needs: [:network_requests],
      cli: ["bree network requests list", "bree network requests approve <id>"],
      api: [
        "GET /api/v0/network/requests",
        "GET /api/v0/network/requests/:id",
        "POST /api/v0/network/requests/:id/approve",
        "POST /api/v0/network/requests/:id/decline"
      ]
    }

  @impl true
  def agents, do: [:front, :task, :run]

  @impl true
  def call(ctx, args), do: Bree.Network.Requests.create(ctx, args)
end
