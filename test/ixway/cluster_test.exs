defmodule Ixway.ClusterTest do
  @moduledoc """
  Proves the multi-node test harness itself works: LocalCluster can boot peers,
  they connect to this node, and code evaluates on them.

  Excluded from `mix test` because spawning peers is slow — run it with
  `mix test.distributed`.
  """

  use ExUnit.Case, async: false

  @moduletag :distributed

  test "peers boot, connect, and run code" do
    # Peers log a Swoosh/hackney warning as they boot: they start :swoosh from
    # their own boot script before LocalCluster's env RPC lands. Cosmetic.
    {:ok, cluster} = LocalCluster.start_link(2)
    {:ok, nodes} = LocalCluster.nodes(cluster)

    assert length(nodes) == 2

    for node <- nodes do
      assert node in Node.list()
      assert :erpc.call(node, Node, :self, []) == node
    end
  end
end
