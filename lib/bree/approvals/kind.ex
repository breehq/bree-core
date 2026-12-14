defmodule Bree.Approvals.Kind do
  @moduledoc """
  What a kind of approval decides for itself (ADR 0035): who may choose which
  option, what deciding does, and how it's put to people in Slack.
  `Bree.Approvals` does the rest the same way for every kind: storing,
  locking, expiry, listing, Slack messages and their buttons, and telling
  whoever waits.
  """

  alias Bree.Accounts.Principal
  alias Bree.Approvals.Approval

  @typedoc "`{:approve, option}` or `:decline`."
  @type decision :: {:approve, String.t()} | :decline

  @doc "The approve options `principal` may choose, best first; `[]` when they can't approve."
  @callback options(Approval.t(), Principal.t()) :: [String.t()]

  @doc "Whether `principal` may decline it."
  @callback may_decline?(Approval.t(), Principal.t()) :: boolean

  @doc """
  Decides the locked, pending approval, in the caller's transaction: checks
  what's specific to the kind, does what the decision means and closes the
  approval with `Bree.Approvals.close!/4`.
  """
  @callback decide(Bree.Scope.t(), Approval.t(), decision) :: {:ok, Approval.t()} | {:error, term}

  @doc "What happens once nobody decided in time, after it's closed as `expired`."
  @callback expired(Approval.t()) :: :ok

  @doc "Who's asked in Slack."
  @callback recipients(Approval.t()) :: [Principal.t()]

  @doc "The Slack text that asks, in mrkdwn, with people's and agents' words escaped."
  @callback prompt(Approval.t()) :: String.t()

  @doc "A button's label for an approve option."
  @callback option_label(String.t()) :: String.t()

  @doc "What a closed approval's messages say instead of their buttons."
  @callback outcome_text(Approval.t(), by :: String.t() | nil, at :: integer) :: String.t()

  @doc "The reply to a click in Slack, or nil for none."
  @callback click_reply(Approval.t() | nil, result :: term) :: String.t() | nil

  @optional_callbacks expired: 1, outcome_text: 3, click_reply: 2
end
