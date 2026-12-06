defmodule Bree.DistTLSTest do
  @moduledoc """
  Distribution over TLS refuses a node without a certificate from the core's
  CA, whatever cookie it has. Runs under `bin/test-dist-tls`.
  """
  use ExUnit.Case, async: false

  @moduletag dist_tls: :only

  setup do
    unless Node.alive?(),
      do: {:ok, _} = Node.start(:"bree-test-#{System.unique_integer([:positive])}@127.0.0.1")

    dir = Path.join(System.tmp_dir!(), "bree-dist-tls-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  # A node with the right cookie and its own options, under a CA of its own.
  defp stranger(dir, options) do
    opts = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    root = :public_key.pkix_test_root_cert(~c"stranger CA", opts)
    chain = %{root: root, intermediates: [], peer: opts}

    %{server_config: own} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    conf = Path.join(dir, "stranger.conf")
    File.write!(conf, :io_lib.format("~p.~n", [options.(own)]))

    {:ok, peer, node} =
      :peer.start(%{
        name: :"bree-stranger-#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: [
          ~c"-setcookie",
          Atom.to_charlist(Node.get_cookie()),
          ~c"-proto_dist",
          ~c"inet_tls",
          ~c"-ssl_dist_optfile",
          String.to_charlist(conf)
        ]
      })

    on_exit(fn -> :peer.stop(peer) end)
    {peer, node}
  end

  defp refused?(peer, node) do
    not Node.connect(node) and not :peer.call(peer, :net_kernel, :connect_node, [node()])
  end

  test "a node with a certificate from another CA is refused, both ways", %{dir: dir} do
    {peer, node} =
      stranger(dir, fn own ->
        [
          server: [cert: own[:cert], key: own[:key], cacerts: own[:cacerts]],
          client: [
            cert: own[:cert],
            key: own[:key],
            verify: :verify_none,
            server_name_indication: :disable
          ]
        ]
      end)

    assert refused?(peer, node)
    refute node in Node.list(:connected)
  end

  test "a node without a certificate is refused", %{dir: dir} do
    {peer, node} =
      stranger(dir, fn own ->
        [server: [cert: own[:cert], key: own[:key]], client: [verify: :verify_none]]
      end)

    assert refused?(peer, node)
    refute node in Node.list(:connected)
  end
end
