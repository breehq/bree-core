defmodule Bree.ClusterPeersTest do
  use ExUnit.Case, async: false

  test "ignores an empty list and this node" do
    assert :ignore = Bree.ClusterPeers.init([])
    assert :ignore = Bree.ClusterPeers.init([node()])
  end

  test "connects to a named peer" do
    unless Node.alive?(),
      do: {:ok, _} = Node.start(:"bree-test-#{System.unique_integer([:positive])}@127.0.0.1")

    {:ok, peer, peer_node} =
      :peer.start(%{
        name: :"bree-peers-#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
      })

    on_exit(fn -> :peer.stop(peer) end)
    refute peer_node in Node.list()

    :ok = :net_kernel.monitor_nodes(true)
    start_supervised!({Bree.ClusterPeers, [node(), peer_node]})
    assert_receive {:nodeup, ^peer_node}, 5_000
  end
end
