defmodule Ixway.Shape.OriginalsClusterTest do
  @moduledoc """
  Cross-node retrieval: the originals store is per node, but `fetch/2`
  reads through to the connected peers on a local miss, so a marker minted
  on the node that shaped the block redeems from whichever node the
  balancer lands `ixway_retrieve` on.

  What this proves is the mechanism, not a topology: there is no
  multi-replica deployment to measure yet.

  Excluded from `mix test` because spawning peers is slow — run it with
  `mix test.distributed`.
  """

  use ExUnit.Case, async: false

  @moduletag :distributed
  @moduletag timeout: 120_000

  alias Ixway.Shape.{Marker, Originals}

  @owner "key-cluster-owner"
  @other "key-cluster-other"
  @dashboard_logger_handler Phoenix.LiveDashboard.LoggerPubSubBackend

  test "a marker put on one node redeems on another, and only for its owner" do
    # Peers log a Swoosh/hackney warning as they boot: cosmetic (see
    # Ixway.ClusterTest).
    {:ok, cluster} = LocalCluster.start_link(2)
    {:ok, [first, second]} = LocalCluster.nodes(cluster)

    boot_ixway!(first)
    boot_ixway!(second)

    bytes = "the original tool output\n" <> String.duplicate("x", 4_096)
    marker = Marker.id(bytes)

    assert :erpc.call(first, Originals, :put, [marker, bytes, @owner]) == :ok

    # The second node never saw the put, and its own table still says so...
    assert :erpc.call(second, Originals, :fetch_local, [marker, @owner]) == :error

    # ...but `fetch/2` reads it through the cluster, byte for byte.
    assert :erpc.call(second, Originals, :fetch, [marker, @owner]) == {:ok, bytes}

    # The fan-out does not widen authorization: a key that did not shape
    # these bytes gets the same answer as a miss, on any node.
    assert :erpc.call(second, Originals, :fetch, [marker, @other]) == :error
    assert :erpc.call(first, Originals, :fetch, [marker, @other]) == :error

    # And a marker nobody holds is a miss everywhere rather than a hang.
    unheld = Marker.id("never put anywhere")
    assert :erpc.call(second, Originals, :fetch, [unheld, @owner]) == :error
  end

  # Two things stand between a fresh peer and a running :ixway, and the
  # second is a consequence of the first.
  #
  # The Swoosh boot warning `Ixway.ClusterTest` calls cosmetic is not: a
  # peer loads :swoosh after LocalCluster's env RPC, resetting :api_client
  # to its hackney default, which fails :swoosh's start and takes the
  # `ensure_all_started(:ixway)` LocalCluster itself runs down with it. That
  # failure **rolls back** the applications the call had started, and
  # Phoenix.LiveDashboard's `:logger` handler does not come out with it —
  # the app adds it in `start/2` and has no `stop/1`. So a retry dies at
  # `add_logger_backend` with `:already_exist`, and the peer runs while the
  # app under test does not. Re-assert the env, drop the stranded handler,
  # and finish the boot before relying on the peer.
  defp boot_ixway!(peer) do
    :ok = :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false])
    _stranded = :erpc.call(peer, :logger, :remove_handler, [@dashboard_logger_handler])
    {:ok, _apps} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
    :ok
  end
end
