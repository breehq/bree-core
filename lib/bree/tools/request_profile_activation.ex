defmodule Bree.Tools.RequestProfileActivation do
  @moduledoc "Asks the organization's owners to make a profile's version active (ADR 0040)."
  @behaviour Bree.Tools.Tool

  @impl true
  def name, do: "request_profile_activation"

  @impl true
  def description,
    do:
      "Profile activation request: asks the organization's owners to make a published version " <>
        "of one of its agent profiles the active one. Nothing changes until an owner approves."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "profile" => %{"type" => "string", "description" => "The profile's name"},
        "version" => %{"type" => "integer", "description" => "The version's number"},
        "move_open" => %{
          "type" => "boolean",
          "description" => "Whether open conversations move to it too; false by default"
        }
      },
      "required" => ["profile", "version"]
    }

  @impl true
  def catalog,
    do: %{
      section: :people,
      when: "When someone asks for a profile's version to go live.",
      keywords: ["profile", "activate", "version", "publish", "instructions", "go live"],
      cli: ["bree profiles activate", "bree approvals list"],
      api: [
        "POST /api/v0/profiles/:name/versions/:number/activate",
        "GET /api/v0/approvals"
      ]
    }

  @impl true
  def agents, do: [:front]

  @impl true
  def call(ctx, args) do
    Bree.Profiles.Approvals.request(
      ctx,
      args["profile"],
      args["version"],
      args["move_open"] == true
    )
  end
end
