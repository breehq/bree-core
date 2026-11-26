defmodule Mix.Tasks.Bree.SetupCode do
  @shortdoc "Issues a new setup code for this install"
  @moduledoc """
  Issues a one-time setup code (ADR 0011) and retires unused ones. Whoever signs
  up with it becomes an admin of this install. In a release:
  `bin/bree eval "IO.puts Bree.Auth.SetupCodes.issue()"`.
  """
  use Mix.Task

  @impl true
  def run(_args) do
    Mix.Task.run("app.start")
    code = Bree.Auth.SetupCodes.issue()
    Mix.shell().info("Setup code (works once, for 24 hours): #{code}")
    Mix.shell().info("Use it with: bree auth signup --server <URL> --setup-code #{code}")
  end
end
