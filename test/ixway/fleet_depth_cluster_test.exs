defmodule Ixway.FleetDepthClusterTest do
  @moduledoc """
  Proves the cross-node depth fix on a real cluster, not just against simulated
  broadcasts: a peer holding the only slot of a shared serialized engine makes
  *another* node's `Saturation` latch, and busy time observed on one node
  converges into another node's utilization window.

  The lease carries an entry, so it *is* announced — node-locally. No
  per-request message crosses the cluster: the open, the close and the
  dashboard digest that coalesces them all stay on the node that proxied the
  request, and the ~250ms absolute depth snapshot is the only way another node
  learns the depth. That is what keeps each node's work proportional to its
  own request rate rather than the cluster's.

  Excluded from `mix test` because spawning peers is slow — run it with
  `mix test.distributed`.
  """

  use ExUnit.Case, async: false

  @moduletag :distributed
  @moduletag timeout: 120_000

  alias Ixway.Gateway.{Backend, FleetDepth, InFlight, Saturation, Utilization}
  alias Ixway.Observe.TailDigest

  @backend_id "fleet-cluster-shared"

  test "one node's depth and busy time reach another node's saturation and utilization" do
    # Peers log a Swoosh/hackney warning as they boot: cosmetic (see
    # Ixway.ClusterTest).
    {:ok, cluster} = LocalCluster.start_link(2)
    {:ok, [first, second]} = LocalCluster.nodes(cluster)

    boot_ixway!(first)
    boot_ixway!(second)

    # This (primary) node also runs the app; watch the fleet topic here to
    # ride the actual cross-node broadcasts as the test's clock — and the
    # in-flight and digest topics, which must stay silent here.
    Phoenix.PubSub.subscribe(Ixway.PubSub, FleetDepth.topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, InFlight.topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, TailDigest.topic())

    # Utilization precondition on the second node: an already-old window with
    # zero busy time, so a folded remote delta becomes an observable fraction
    # (observed/1 refuses windows younger than a minute).
    :ok = :erpc.call(second, Utilization, :put_window, [@backend_id, 600_000, 0])

    # Hold a lease on the first node from a process that outlives this erpc
    # call: the Agent's init runs checkout, the Agent keeps the lease (and is
    # what InFlight monitors) until the cluster is torn down.
    request_id = Ecto.UUID.generate()

    entry = %{
      request_id: request_id,
      session_id: "cluster-session",
      requested_model: "m",
      resolved_model: "m",
      backend_id: @backend_id,
      stream: true,
      started_at: DateTime.utc_now()
    }

    {:ok, _holder} =
      :erpc.call(first, Agent, :start, [InFlight, :checkout, [@backend_id, entry], []])

    assert :erpc.call(first, InFlight, :depth, [@backend_id]) == 1

    # The open is announced on the first node only. Its digest — flushed now
    # rather than on its timer — is published there only too: every node's
    # digest already carries the whole cluster's settled rows (the settlement
    # topic crosses the cluster), so a cluster-wide digest handed each viewer
    # one copy of every row per node.
    :ok = :erpc.call(first, TailDigest, :flush, [])
    refute_receive {:request_started, %{request_id: ^request_id}}, 1_000

    refute_received {:tail_digest, %{started: [%{request_id: ^request_id} | _]}}

    # Busy time observed on the first node; the coalesced ~1s flush carries it.
    :ok = :erpc.call(first, Utilization, :observe, [@backend_id, 30_000])

    # The first node's snapshot tick announces the depth cluster-wide.
    assert_receive {:fleet_depth_snapshot, ^first, %{@backend_id => 1}}, 30_000

    # The second node's saturation must see the first node's depth: local 0 +
    # remote 1 against max_parallel 1 — the k × max_parallel over-admission,
    # closed.
    backend = %Backend{
      id: @backend_id,
      dialect: :anthropic,
      base_url: "http://localhost:1",
      max_parallel: 1
    }

    assert eventually(fn ->
             # get_state flushes the peer's FleetDepth mailbox, so anything
             # PubSub already delivered is applied before we read.
             :erpc.call(second, :sys, :get_state, [FleetDepth])
             :erpc.call(second, Saturation, :check, [backend]) == {:saturated, 1, 1}
           end)

    # And this node mirrors it too — every node sees every other node.
    assert FleetDepth.remote_depth(@backend_id) >= 1

    # The busy-ms delta arrives coalesced, attributed to the observing node...
    assert_receive {:utilization_delta, ^first, %{@backend_id => 30_000}}, 30_000

    # ...and converges into the second node's window: 30s busy over the ~600s
    # window it opened above.
    assert eventually(fn ->
             :erpc.call(second, :sys, :get_state, [FleetDepth])

             case :erpc.call(second, Utilization, :observed, [@backend_id]) do
               :unknown -> false
               fraction -> abs(fraction - 30_000 / 600_000) < 0.01
             end
           end)
  end

  # The Swoosh boot warning Ixway.ClusterTest calls cosmetic has a
  # non-cosmetic consequence: a peer can load :swoosh after LocalCluster's
  # env RPC, resetting :api_client to its hackney default, which fails
  # :swoosh's start and silently takes :ixway's `ensure_all_started` down
  # with it — the peer runs, but the app under test does not.
  #
  # That failed start also **rolls back** what it had already started, and
  # Phoenix.LiveDashboard's `:logger` handler does not come out with it: the
  # app adds it in `start/2` and has no `stop/1`. So the retry here dies at
  # `add_logger_backend` with `:already_exist` unless the stranded handler
  # is dropped first. Re-assert the env, drop it, then finish the boot.
  defp boot_ixway!(peer) do
    :ok = :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false])

    _stranded =
      :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])

    {:ok, _apps} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
    :ok
  end

  # Bounded retry paced by the message queue rather than the scheduler: each
  # attempt arms a one-shot timer and waits on it, so there is no sleeping
  # process to misjudge how long delivery takes.
  defp eventually(check), do: eventually(check, System.monotonic_time(:millisecond) + 20_000)

  defp eventually(check, deadline) do
    cond do
      check.() ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        ref = make_ref()
        Process.send_after(self(), {:retry, ref}, 250)
        assert_receive {:retry, ^ref}, 1_000
        eventually(check, deadline)
    end
  end
end
