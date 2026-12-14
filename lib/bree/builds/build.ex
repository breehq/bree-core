defmodule Bree.Builds.Build do
  @moduledoc """
  One build of an environment a repository defines, at one commit (ADRs 0016,
  0019). `building` while
  the builder runs its steps, `warming` while the warm stage runs on Substrate,
  then `ready` with the template and warm tag that workspaces start from, or
  `failed` with the error. `digest` names what the build is built from
  (ADR 0022), so a build is reused by digest. `key` names what the warm stage
  depends on (the image and the runtime), so a build with the same key reuses a
  ready one's template and tag. A build from a task's workspace has the task
  and no ref; its commit is the workspace's HEAD.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "environment_builds" do
    field :org_id, :binary_id
    field :repository_id, :binary_id
    field :environment, :string
    field :principal_id, :binary_id
    field :tree, :string
    field :ref, :string
    field :commit, :string
    field :digest, :string
    field :contents, :string
    # A push to its branch arrived while it built: the branch is followed when it ends.
    field :behind, :boolean, default: false
    field :task_id, :binary_id
    # How it was asked for: "no_cache" reruns every step, "rerun" the steps named.
    field :options, :map, default: %{}
    field :status, :string
    field :steps, :map, default: %{}
    field :image, :string
    field :runtime, :map
    # Its environment's network requests, as the builder reported them (ADR 0033).
    field :network, :map
    field :key, :string
    field :template, :string
    field :warm_tag, :string
    # The sandbox its warm stage runs in, while it does.
    field :warm_sandbox, :string
    field :error, :string
    field :finished_at, :utc_datetime_usec
    timestamps()
  end
end
