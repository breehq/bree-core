defmodule Bree.Audit do
  @moduledoc "The append-only record of everything that acts, attributed to a principal."

  alias Bree.Repo
  alias Bree.Audit.Event

  @doc """
  Records an event. `org_id` is nil for install-level events, which need system
  scope. `opts`: `:principal_id`, `:user_id`, `:agent_id`, `:subject` (a struct
  with `id`), `:outcome` (default `"ok"`), `:data`.
  """
  def record!(org_id, action, opts \\ []) do
    subject = opts[:subject]

    event =
      Repo.insert!(%Event{
        org_id: org_id,
        action: action,
        principal_id: opts[:principal_id],
        user_id: opts[:user_id],
        agent_id: opts[:agent_id],
        subject_type: subject && subject.__struct__ |> Module.split() |> List.last(),
        subject_id: subject && subject.id,
        outcome: opts[:outcome] || "ok",
        data: opts[:data] || %{}
      })

    if String.starts_with?(action, "extension."),
      do: Bree.Extensions.Feed.audited(org_id, action, subject, opts)

    event
  end
end
