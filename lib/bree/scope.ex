defmodule Bree.Scope do
  @moduledoc """
  Who is acting, and in which organization. Every domain function that reads or
  writes tenant data takes a scope and stays inside `scope.org`.
  """

  alias Bree.Accounts.{Organization, Principal}

  @enforce_keys [:org, :principal]
  defstruct [:org, :principal]

  @type t :: %__MODULE__{org: Organization.t(), principal: Principal.t()}

  def new(%Organization{} = org, %Principal{org_id: org_id} = principal) when org_id == org.id,
    do: %__MODULE__{org: org, principal: principal}
end
