defmodule Bree.ReleaseEnvTest do
  use ExUnit.Case, async: true

  @script Path.expand("../../rel/env.sh.eex", __DIR__)

  # What the release's environment script exports, or why it refused to start.
  # It's sourced as the release script sources it: RELEASE_TMP isn't set yet.
  defp env(vars) do
    root = Path.join(System.tmp_dir!(), "bree-rel-#{System.unique_integer([:positive])}")
    tmp = Path.join(root, "tmp")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    {out, status} =
      System.cmd(
        "sh",
        [
          "-c",
          ~s(. "#{@script}"; echo "$RELEASE_DISTRIBUTION|$RELEASE_NODE|$ELIXIR_ERL_OPTIONS")
        ],
        env: [{"RELEASE_ROOT", root}, {"RELEASE_TMP", nil}, {"ELIXIR_ERL_OPTIONS", ""} | vars],
        stderr_to_stdout: true
      )

    {status, String.trim(out), tmp}
  end

  test "a node without a cluster to join doesn't distribute" do
    assert {0, "none||", _} = env([])
  end

  test "a clustered node listens on one port, and only over TLS with certificates" do
    cluster = [
      {"BREE_CLUSTER_QUERY", "bree-core-nodes.bree.svc"},
      {"BREE_NODE_ADDRESS", "10.0.0.7"}
    ]

    assert {1, refusal, _} = env(cluster)
    assert refusal =~ "BREE_DIST_CERT_FILE"

    files = for name <- ~w(cert key ca), do: Path.join(System.tmp_dir!(), "bree-dist-#{name}.pem")
    for file <- files, do: File.write!(file, "")
    on_exit(fn -> Enum.each(files, &File.rm/1) end)
    [cert, key, ca] = files

    tls =
      cluster ++
        [{"BREE_DIST_CERT_FILE", cert}, {"BREE_DIST_KEY_FILE", key}, {"BREE_DIST_CA_FILE", ca}]

    assert {0, out, tmp} = env([{"RELEASE_COMMAND", "start"} | tls])
    assert ["name", "bree@10.0.0.7", options] = String.split(out, "|")
    assert options =~ "inet_dist_listen_min 9100 inet_dist_listen_max 9100"
    assert options =~ "-proto_dist inet_tls -ssl_dist_optfile #{tmp}/bree_dist_tls.conf"

    assert File.ls!(tmp) == ["bree_dist_tls.conf"]
    {:ok, [conf]} = :file.consult(Path.join(tmp, "bree_dist_tls.conf"))
    assert conf[:server][:verify] == :verify_peer
    assert conf[:server][:fail_if_no_peer_cert] == true
    assert conf[:client][:cacertfile] == String.to_charlist(ca)

    # Reaching the running node takes TLS too, from a VM that can't have its port.
    for command <- ~w(remote rpc stop) do
      assert {0, out, _} = env([{"RELEASE_COMMAND", command} | tls])
      assert out =~ "-proto_dist inet_tls"
      refute out =~ "inet_dist_listen"
    end

    assert {0, plain, _} = env(cluster ++ [{"BREE_DIST_TLS", "off"}, {"BREE_DIST_PORT", "9200"}])
    assert plain =~ "inet_dist_listen_min 9200"
    refute plain =~ "inet_tls"
  end
end
