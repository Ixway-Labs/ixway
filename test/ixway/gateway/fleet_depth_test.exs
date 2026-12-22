defmodule Ixway.Gateway.FleetDepthTest do
  @moduledoc """
  The cluster leg of saturation and utilization.

  The defect these pin: `max_parallel` describes the engine, not one node's
  share of it, so k nodes latching on node-local counters admit k × the limit
  onto a shared serialized engine — and each node's utilization window sees
  1/k of the box's busy time, overstating amortized cost in the ledger. The
  mirror must sum peers' coalesced absolute snapshots, ignore its own echoes
  and every per-request announcement, and fail open — stale or missing remote
  state degrades to exactly the node-local behavior.

  Peer traffic is simulated by broadcasting on the real topics with a foreign
  node stamp; ticks are driven by sending the timer messages directly, so
  nothing here waits on the wall clock.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.{Backend, FleetDepth, InFlight, Saturation, Utilization}

  @peer :"peer1@fleet-depth-test"
  @other_peer :"peer2@fleet-depth-test"

  setup do
    reset_all()
    on_exit(&reset_all/0)
    :ok
  end

  # `Ixway.GlobalState.reset/0`, not the `isolate/0` setup helper: this
  # runs from `on_exit`, and the shim registers an `on_exit` of its own, which
  # ExUnit refuses outside the test process.
  defp reset_all do
    Ixway.GlobalState.reset()
    FleetDepth.reset()
    Utilization.reset()
  end

  # Local PubSub dispatch runs in the broadcasting process, so once these
  # return the message is in FleetDepth's mailbox; flush/0 then serializes
  # behind it.
  defp broadcast_inflight(message),
    do: Phoenix.PubSub.broadcast(Ixway.PubSub, InFlight.topic(), message)

  defp broadcast_fleet(message),
    do: Phoenix.PubSub.broadcast(Ixway.PubSub, FleetDepth.topic(), message)

  defp flush, do: :sys.get_state(FleetDepth)

  defp entry(backend_id, origin) do
    %{
      request_id: Ecto.UUID.generate(),
      session_id: nil,
      requested_model: "m",
      resolved_model: "m",
      backend_id: backend_id,
      stream: false,
      started_at: DateTime.utc_now(),
      node: origin
    }
  end

  defp backend(id, max_parallel) do
    %Backend{
      id: id,
      dialect: :anthropic,
      base_url: "http://localhost:1",
      max_parallel: max_parallel
    }
  end

  describe "the remote depth mirror" do
    test "a peer's per-request announcements do not move the mirror; its snapshots do" do
      # Per-request opens and closes are node-local: carrying them to every
      # node made each node's work grow with the whole cluster's request rate.
      # A peer's depth arrives only as its coalesced absolute snapshot.
      broadcast_inflight({:request_started, entry("fleet-a", @peer)})
      broadcast_inflight({:request_started, entry("fleet-a", @peer)})
      flush()
      assert FleetDepth.remote_depth("fleet-a") == 0

      broadcast_fleet({:fleet_depth_snapshot, @peer, %{"fleet-a" => 2}})
      flush()
      assert FleetDepth.remote_depth("fleet-a") == 2

      broadcast_inflight({:request_closed, entry("fleet-a", @peer)})
      flush()
      assert FleetDepth.remote_depth("fleet-a") == 2
    end

    test "this node's own snapshot never counts as remote" do
      # Local depth is read straight from InFlight; mirroring our own
      # snapshot would double-count every local request.
      InFlight.checkout("fleet-local")
      broadcast_fleet({:fleet_depth_snapshot, node(), %{"fleet-local" => 1}})
      flush()

      assert InFlight.depth("fleet-local") == 1
      assert FleetDepth.remote_depth("fleet-local") == 0
    end

    test "a node's snapshot replaces what it said before" do
      broadcast_fleet({:fleet_depth_snapshot, @peer, %{"fleet-c" => 3}})
      flush()
      assert FleetDepth.remote_depth("fleet-c") == 3

      broadcast_fleet({:fleet_depth_snapshot, @peer, %{"fleet-c" => 1}})
      flush()
      assert FleetDepth.remote_depth("fleet-c") == 1

      broadcast_fleet({:fleet_depth_snapshot, @peer, %{}})
      flush()
      assert FleetDepth.remote_depth("fleet-c") == 0
    end

    test "snapshots replace only the broadcasting node's entries" do
      broadcast_fleet({:fleet_depth_snapshot, @peer, %{"fleet-d" => 2}})
      broadcast_fleet({:fleet_depth_snapshot, @other_peer, %{"fleet-d" => 3}})
      flush()
      assert FleetDepth.remote_depth("fleet-d") == 5

      broadcast_fleet({:fleet_depth_snapshot, @peer, %{}})
      flush()
      assert FleetDepth.remote_depth("fleet-d") == 3
    end

    test "a silent node is swept on the next tick after the staleness window" do
      # A node that stopped snapshotting is crashed or partitioned; counting
      # its ghost depth would divert traffic on a signal nobody maintains.
      broadcast_fleet({:fleet_depth_snapshot, @peer, %{"fleet-e" => 4}})
      broadcast_fleet({:fleet_depth_snapshot, @other_peer, %{"fleet-e" => 2}})
      flush()
      assert FleetDepth.remote_depth("fleet-e") == 6

      long_ago = System.monotonic_time(:millisecond) - FleetDepth.stale_ms() - 1

      :sys.replace_state(FleetDepth, fn state ->
        put_in(state.peers[@peer], {%{"fleet-e" => 4}, long_ago})
      end)

      send(Process.whereis(FleetDepth), :snapshot)
      flush()

      assert FleetDepth.remote_depth("fleet-e") == 2
    end

    test "a mirror row nobody refreshed fails open" do
      # The reader's own guard, for a mirror whose server has stopped
      # maintaining it: past its freshness bound a row reads as no depth.
      now = System.monotonic_time(:millisecond)
      :ets.insert(FleetDepth.table(), {"fleet-fresh", 4, now + 5_000})
      :ets.insert(FleetDepth.table(), {"fleet-expired", 4, now - 1})

      assert FleetDepth.remote_depth("fleet-fresh") == 4
      assert FleetDepth.remote_depth("fleet-expired") == 0
    end

    test "a nodedown purges that node's entries immediately" do
      broadcast_fleet({:fleet_depth_snapshot, @peer, %{"fleet-f" => 2, "fleet-g" => 1}})
      broadcast_fleet({:fleet_depth_snapshot, @other_peer, %{"fleet-f" => 1}})
      flush()
      assert FleetDepth.remote_depth("fleet-f") == 3

      send(Process.whereis(FleetDepth), {:nodedown, @peer})
      flush()

      assert FleetDepth.remote_depth("fleet-f") == 1
      assert FleetDepth.remote_depth("fleet-g") == 0
    end

    test "the tick broadcasts local depths, one empty snapshot after draining, then silence" do
      Phoenix.PubSub.subscribe(Ixway.PubSub, FleetDepth.topic())
      me = node()

      # The snapshot is the only thing that carries this node's depth to its
      # peers — for a lease with an entry exactly as for one without.
      lease = InFlight.checkout("fleet-tick")
      send(Process.whereis(FleetDepth), :snapshot)
      assert_receive {:fleet_depth_snapshot, ^me, %{"fleet-tick" => 1}}, 1_000

      InFlight.checkin(lease)
      send(Process.whereis(FleetDepth), :snapshot)
      assert await_snapshot(me, &(map_size(&1) == 0)) == %{}

      # Drained and the drain already announced: further ticks stay silent,
      # so an idle fleet costs no broadcast traffic. Dispatch to this topic
      # runs in FleetDepth's own process, so once flush/0 returns, a snapshot
      # it was going to send would already be in our mailbox.
      send(Process.whereis(FleetDepth), :snapshot)
      flush()
      refute_received {:fleet_depth_snapshot, ^me, _depths}

      # This test drives the timer messages itself, so it must also show the
      # wall-clock tick is still armed — a broken re-arm would silence the
      # fleet in production while every message-driven assertion stayed green.
      # And armed short: with no per-request deltas, the snapshot interval *is*
      # how stale a peer's view of this node's depth can get.
      assert %{snapshot_timer: timer} = :sys.get_state(FleetDepth)
      remaining = Process.read_timer(timer)
      assert is_integer(remaining)
      assert remaining <= 500
    end
  end

  describe "saturation with remote depth" do
    test "fresh remote depth saturates a backend this node never dispatched to" do
      b = backend("fleet-sat", 2)
      broadcast_fleet({:fleet_depth_snapshot, @peer, %{"fleet-sat" => 2}})
      flush()

      assert {:saturated, 2, 2} = Saturation.check(b)
    end

    test "local and remote depth sum against the shared limit" do
      # One request here plus one on a peer fills a max_parallel of 2 —
      # the k × max_parallel over-admission.
      b = backend("fleet-sum", 2)
      InFlight.checkout("fleet-sum")
      broadcast_fleet({:fleet_depth_snapshot, @peer, %{"fleet-sum" => 1}})
      flush()

      assert {:saturated, 2, 2} = Saturation.check(b)
    end

    test "stale remote depth fails open to local-only" do
      b = backend("fleet-stale", 1)
      now = System.monotonic_time(:millisecond)
      :ets.insert(FleetDepth.table(), {"fleet-stale", 5, now - 1})

      assert Saturation.check(b) == :available
    end
  end

  describe "utilization across the fleet" do
    test "observe accumulates a pending delta; folding a remote one does not" do
      # Suspended so the 1s flush cannot drain pending mid-assertion.
      :sys.suspend(FleetDepth)
      on_exit(fn -> :sys.resume(FleetDepth) end)

      Utilization.observe("fleet-p", 40)
      Utilization.observe("fleet-p", 60)
      Utilization.fold_remote("fleet-q", 500)

      # fold_remote must not re-enter pending — a peer's delta echoed back
      # out would circulate the cluster forever.
      assert Utilization.take_pending() == %{"fleet-p" => 100}
      assert Utilization.take_pending() == %{}
    end

    test "a folded remote delta lands in the same window observe writes" do
      Utilization.put_window("fleet-r", 120_000, 6_000)
      Utilization.fold_remote("fleet-r", 6_000)

      assert_in_delta Utilization.observed("fleet-r"), 12_000 / 120_000, 0.005
    end

    test "pending deltas flush as one coalesced broadcast per node" do
      Phoenix.PubSub.subscribe(Ixway.PubSub, FleetDepth.topic())
      me = node()

      Utilization.observe("fleet-s", 700)
      Utilization.observe("fleet-s", 300)

      # The natural 1s flush may split the two observes across broadcasts;
      # what must hold is that exactly 1000 busy-ms arrive, in few messages.
      assert await_delta_total(me, "fleet-s", 1_000) == 1_000
    end

    test "a peer's delta folds into this node's window; its own echo does not" do
      Utilization.put_window("fleet-t", 600_000, 0)

      broadcast_fleet({:utilization_delta, @peer, %{"fleet-t" => 30_000}})
      flush()
      assert_in_delta Utilization.observed("fleet-t"), 30_000 / 600_000, 0.005

      broadcast_fleet({:utilization_delta, node(), %{"fleet-t" => 999_999}})
      flush()
      assert_in_delta Utilization.observed("fleet-t"), 30_000 / 600_000, 0.005
    end
  end

  # The app's own snapshot tick can interleave broadcasts with the ones a test
  # drives, so assertions on "the snapshot that says X" skip past the others
  # rather than assuming the next message is theirs.
  defp await_snapshot(origin, pred) do
    assert_receive {:fleet_depth_snapshot, ^origin, depths}, 1_000
    if pred.(depths), do: depths, else: await_snapshot(origin, pred)
  end

  defp await_delta_total(origin, backend_id, want, acc \\ 0) do
    assert_receive {:utilization_delta, ^origin, deltas}, 1_000
    total = acc + Map.get(deltas, backend_id, 0)
    if total >= want, do: total, else: await_delta_total(origin, backend_id, want, total)
  end
end
