defmodule Bree.Extensions.Intent do
  @moduledoc """
  A button an extension posted, and, when it carries one, the exact action a
  member's click authorizes (ADR 0030). The core stores it when the button is
  posted and shows it in the confirmation, so the label an extension chose
  can't stand for something else. An intent is used once.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "extension_intents" do
    field :org_id, :binary_id
    field :extension_id, :binary_id
    field :workflow_instance_id, :binary_id
    field :button, :string
    field :action, :string
    field :arguments, :map, default: %{}
    field :label, :string
    field :used_by_id, :binary_id
    field :used_at, :utc_datetime_usec
    field :delivery_id, :binary_id
    timestamps(updated_at: false)
  end

  @actions ~w(github.request http.request tasks.start)

  @doc "The actions a click may authorize."
  def actions, do: @actions

  @doc "What a click authorizes, in the core's words: the whole request, so nothing is hidden behind the label."
  def describe(%__MODULE__{action: "github.request", arguments: a}),
    do: "This will send #{a["method"] || "GET"} #{a["path"]} to GitHub as you#{body(a["body"])}"

  def describe(%__MODULE__{action: "http.request", arguments: a}),
    do:
      "This will send #{a["method"] || "GET"} to #{a["url"]}, on your behalf, using #{a["secret"]}#{body(a["body"])}"

  def describe(%__MODULE__{action: "tasks.start", arguments: a}),
    do:
      "This will start a task in #{a["repository"]} that pushes as you, with these instructions: #{a["instructions"]}"

  def describe(%__MODULE__{}), do: "No action."

  defp body(nil), do: "."
  defp body(b), do: ", with: " <> Jason.encode!(b)

  @doc "Whether the extension could perform the intent's action at all."
  def permitted(ctx, "tasks.start", _args) do
    if ctx.version.permissions["tasks"]["start"],
      do: :ok,
      else: {:error, "denied", "the extension wasn't granted tasks.start"}
  end

  def permitted(ctx, "http.request", %{"secret" => s}) do
    if Enum.any?(ctx.version.permissions["secrets"], &(&1["name"] == s)),
      do: :ok,
      else: {:error, "denied", "secret #{s} isn't among the extension's secrets"}
  end

  def permitted(_ctx, "http.request", _),
    do: {:error, "invalid", "an http intent names its secret"}

  def permitted(ctx, "github.request", _args) do
    if map_size(ctx.version.permissions["github"]) > 0,
      do: :ok,
      else: {:error, "denied", "the extension has no GitHub permissions"}
  end
end
