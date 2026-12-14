defmodule Bree.SandboxAuthSubstrateTest do
  use ExUnit.Case, async: true

  @moduletag :substrate

  # The dev issuer through `bin/dev core`'s port-forward. BREE_DEV_STATE overrides the
  # home repo's .dev/ when the core is not checked out at <home>/core.
  test "fetches the dev issuer's key set" do
    dev_state = System.get_env("BREE_DEV_STATE", Path.expand("../.dev", File.cwd!()))

    config = [
      issuer: "https://idp.ate-system.svc",
      audience: "bree-core",
      jwks_connect_url: "https://localhost:18445",
      ca_file: Path.join(dev_state, "core-identity/ca.pem"),
      server_name: "idp.ate-system.svc"
    ]

    start_supervised!({Bree.SandboxAuth, name: :dev_idp, config: config})
    assert {:ok, [_ | _]} = Bree.SandboxAuth.refresh(:dev_idp)
  end
end
