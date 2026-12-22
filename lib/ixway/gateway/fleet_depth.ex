defmodule Ixway.Gateway.FleetDepth do
  @moduledoc """
  Every node's view of every *other* node's in-flight depth, plus the
  cluster-wide leg of utilization accounting.

  ## Why node-local counters were not enough

  `max_parallel` describes the **engine's** total capacity, not this node's
  share of it. On a k-node cluster fronting one shared serialized engine, each
  node comparing the limit against only its own `InFlight` counters admits up
  to k × `max_parallel` concurrent requests before the first diversion — the
  protective mechanism erodes silently along the architecture's primary
  scaling axis. Utilization had the sibling defect:
  each node's window saw ~1/k of the box's true busy time, so the amortized
  on-prem cost written into the tamper-evident ledger was overstated ~k×.
  This server closes both gaps without a single per-request message.

  ## One feed: coalesced absolute snapshots

  Every node broadcasts `{node, %{backend_id => depth}}` — its whole
  `InFlight.depths/0` — every 250ms while it has any depth, plus one empty
  snapshot after draining so peers see the drain. A snapshot **replaces**
  everything this node believed about its sender, so a lost one is corrected
  by the next and nothing can drift.

  There used to be a second feed: ±1 deltas off `InFlight`'s per-request
  open/close announcements, which crossed the cluster, with a ~2s snapshot as
  the drift guard behind them. That made this one process — and every other
  subscriber of the announcement topic, on every node — handle about twice the
  *whole cluster's* request rate, so adding a node added work to every node.
  Announcements are node-local now, and the snapshot cadence is short instead.

  **The accepted trade-off is staleness.** A peer's depth here is up to one
  snapshot interval (plus a PubSub hop) old, where the deltas were one hop
  old. Requests landing on different nodes within one interval can each see
  a shared engine's last free slot, so a k-node burst can over-admit by up to
  (k − 1) nodes' arrivals of one interval before the latch in
  `Ixway.Gateway.Saturation` catches it. 250ms keeps that window small
  against generation times measured in seconds, for four small messages a
  second per busy peer — independent of request rate.

  ## An O(1) read

  The per-peer view lives in this server's state and never on the read path.
  What a request reads is one row per backend, `{backend_id, remote_total,
  fresh_until_ms}`, which this server rewrites whenever a snapshot, a sweep or
  a `:nodedown` changes a backend's total.

  ## Failing open is the safe direction

  A peer whose last snapshot is older than ~10s is dropped at the next tick: a
  silent node is crashed, partitioned, or drained, and counting its ghost depth
  would divert traffic on the strength of a signal nobody is maintaining. (The
  window is kept at its old wall-clock length — forty snapshots now, not five —
  because it answers "is anyone maintaining this", not "how fresh is it".) A
  `:nodedown` drops the node at once. Each row also carries the freshness
  bound of its newest contributor and the reader ignores a row past it, so a
  mirror whose server has wedged fails open on its own. If this server or its
  table is gone entirely, `remote_depth/1` answers 0 and saturation degrades
  to exactly the node-local behavior it had before this module existed — on a
  single node the mirror is empty and behavior is bit-identical.

  ## Utilization deltas are coalesced, not per-settlement

  `Ixway.Gateway.Utilization.observe/2` accumulates busy-ms into a pending
  counter; this server flushes it as one `{node, %{backend_id => busy_ms}}`
  broadcast per ~1s — one message per node per second regardless of settlement
  rate, the same coalescing posture as the depth snapshot. Receivers fold the
  delta into their own window (`Utilization.fold_remote/2`), never back into
  pending, so a delta cannot echo around the cluster. Lost deltas merely
  under-count remote busy time — the same posture as before the fix, never
  worse.
  """

  use GenServer

  alias Ixway.Gateway.{InFlight, Utilization}

  @table __MODULE__.Remote

  # Absolute-depth snapshot cadence, and so the staleness of every peer's view
  # of this node's depth. See "The accepted trade-off" above.
  @snapshot_ms 250

  # Utilization pending-delta flush cadence.
  @flush_ms 1_000

  # Past this, a peer's snapshot describes a fleet state nobody is
  # maintaining — a crash or a partition, not jitter.
  @stale_ms 10_000

  @doc "The topic carrying depth snapshots and utilization deltas."
  @spec topic() :: String.t()
  def topic, do: "gateway:fleet_depth"

  @doc false
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  The summed fresh remote depth for `backend_id` — every *other* node's
  outstanding requests against it, as of their last snapshots.

  One lookup. A row past its freshness bound and a missing table both answer
  0: both fail open to local-only saturation, the safe direction.
  """
  @spec remote_depth(backend_id :: String.t()) :: non_neg_integer()
  def remote_depth(backend_id) when is_binary(backend_id) do
    case :ets.lookup(@table, backend_id) do
      [{^backend_id, total, fresh_until}] ->
        if System.monotonic_time(:millisecond) <= fresh_until, do: total, else: 0

      [] ->
        0
    end
  rescue
    ArgumentError -> 0
  end

  @doc """
  As `remote_depth/1`, for one model on one backend (ADR-0272). The snapshot
  carries per-model depths keyed `{backend_id, model}` beside the backend
  ids, so this is the same one lookup with the same freshness rule.
  """
  @spec remote_model_depth(backend_id :: String.t(), model :: String.t()) :: non_neg_integer()
  def remote_model_depth(backend_id, model) when is_binary(backend_id) and is_binary(model) do
    key = {backend_id, model}

    case :ets.lookup(@table, key) do
      [{^key, total, fresh_until}] ->
        if System.monotonic_time(:millisecond) <= fresh_until, do: total, else: 0

      [] ->
        0
    end
  rescue
    ArgumentError -> 0
  end

  @doc false
  @spec table() :: atom()
  def table, do: @table

  @doc false
  @spec stale_ms() :: pos_integer()
  def stale_ms, do: @stale_ms

  @doc false
  @spec reset() :: :ok
  def reset do
    # Through the server, because the per-peer view is its state: emptying
    # only the table would let the next snapshot or sweep resurrect the rows.
    GenServer.call(__MODULE__, :reset)
  catch
    :exit, _not_running -> :ok
  end

  ## Server

  @impl true
  def init(_opts) do
    # Written only by this server, read per candidate per request.
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])

    Phoenix.PubSub.subscribe(Ixway.PubSub, topic())

    # :error when distribution is off — then there are no peers to track and
    # the staleness window covers any node that appears later.
    _ = :net_kernel.monitor_nodes(true)

    state = %{peers: %{}, had_depths?: false, snapshot_timer: nil, flush_timer: nil}
    {:ok, state |> arm_snapshot() |> arm_flush()}
  end

  @impl true
  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, %{state | peers: %{}}}
  end

  # A peer's absolute snapshot replaces everything we believed about it. Our
  # own is excluded — local depth is read straight from InFlight, and
  # mirroring it here would double-count.
  @impl true
  def handle_info({:fleet_depth_snapshot, origin, depths}, state)
      when is_atom(origin) and origin != node() and is_map(depths) do
    now = System.monotonic_time(:millisecond)

    # A key is a backend id or, since ADR-0272, `{backend_id, model}`. A node
    # that predates the per-model keys drops them here, and so ignores them.
    depths =
      for {backend_id, depth} <- depths,
          depth_key?(backend_id),
          is_integer(depth),
          depth > 0,
          into: %{},
          do: {backend_id, depth}

    {:noreply, put_peer(state, origin, depths, now)}
  end

  def handle_info({:utilization_delta, origin, deltas}, state)
      when is_atom(origin) and origin != node() and is_map(deltas) do
    for {backend_id, busy_ms} <- deltas,
        is_binary(backend_id),
        is_integer(busy_ms),
        busy_ms > 0 do
      Utilization.fold_remote(backend_id, busy_ms)
    end

    {:noreply, state}
  end

  def handle_info(:snapshot, state) do
    depths = Map.merge(InFlight.depths(), InFlight.model_depths())

    # Silent while idle, but a node that just drained announces the empty map
    # once — otherwise remote mirrors would only learn of the drain by letting
    # the entries go stale, diverting traffic for the whole staleness window.
    if map_size(depths) > 0 or state.had_depths? do
      broadcast({:fleet_depth_snapshot, node(), depths})
    end

    state = sweep(state, System.monotonic_time(:millisecond))
    {:noreply, arm_snapshot(%{state | had_depths?: map_size(depths) > 0})}
  end

  def handle_info(:utilization_flush, state) do
    pending = Utilization.take_pending()

    if map_size(pending) > 0 do
      broadcast({:utilization_delta, node(), pending})
    end

    {:noreply, arm_flush(state)}
  end

  # A dead node's depth is not pending work, it is gone — waiting out the
  # staleness window would divert traffic away from capacity that freed up.
  def handle_info({:nodedown, origin}, state), do: {:noreply, drop_peers(state, [origin])}

  def handle_info({:nodeup, _origin}, state), do: {:noreply, state}

  # Our own echoes, malformed payloads, and future event kinds on the topic
  # must not crash the mirror.
  def handle_info(_message, state), do: {:noreply, state}

  defp depth_key?(backend_id) when is_binary(backend_id), do: true
  defp depth_key?({backend_id, model}) when is_binary(backend_id) and is_binary(model), do: true
  defp depth_key?(_key), do: false

  # An empty snapshot removes the peer outright: it contributes nothing, and
  # keeping it would only give the sweep something to walk.
  defp put_peer(state, origin, depths, now) do
    touched = backends_of(state.peers, origin) ++ Map.keys(depths)

    peers =
      if map_size(depths) == 0,
        do: Map.delete(state.peers, origin),
        else: Map.put(state.peers, origin, {depths, now})

    publish(peers, touched)
    %{state | peers: peers}
  end

  defp sweep(state, now) do
    stale = for {origin, {_depths, seen}} <- state.peers, now - seen > @stale_ms, do: origin
    drop_peers(state, stale)
  end

  defp drop_peers(state, []), do: state

  defp drop_peers(state, origins) do
    touched = Enum.flat_map(origins, &backends_of(state.peers, &1))
    peers = Map.drop(state.peers, origins)
    publish(peers, touched)
    %{state | peers: peers}
  end

  defp backends_of(peers, origin) do
    case Map.fetch(peers, origin) do
      {:ok, {depths, _seen}} -> Map.keys(depths)
      :error -> []
    end
  end

  # Rewrites the read-path row of every backend a change touched. O(touched
  # backends × peers) — single digits of each — per snapshot received, and
  # never on the read path. The row's freshness bound is its newest
  # contributor's, so a wedged server's rows age out even with no sweep.
  defp publish(peers, touched) do
    for backend_id <- Enum.uniq(touched) do
      case total(peers, backend_id) do
        {0, _fresh_until} -> :ets.delete(@table, backend_id)
        {total, fresh_until} -> :ets.insert(@table, {backend_id, total, fresh_until})
      end
    end

    :ok
  end

  defp total(peers, backend_id) do
    Enum.reduce(peers, {0, nil}, fn {_origin, {depths, seen}}, {sum, fresh_until} ->
      case Map.fetch(depths, backend_id) do
        {:ok, depth} -> {sum + depth, later(fresh_until, seen + @stale_ms)}
        :error -> {sum, fresh_until}
      end
    end)
  end

  defp later(nil, bound), do: bound
  defp later(current, bound), do: max(current, bound)

  # Cancel-then-rearm keeps exactly one timer alive per cadence even when a
  # test drives ticks by sending the messages directly.
  defp arm_snapshot(state) do
    if state.snapshot_timer, do: Process.cancel_timer(state.snapshot_timer)
    %{state | snapshot_timer: Process.send_after(self(), :snapshot, @snapshot_ms)}
  end

  defp arm_flush(state) do
    if state.flush_timer, do: Process.cancel_timer(state.flush_timer)
    %{state | flush_timer: Process.send_after(self(), :utilization_flush, @flush_ms)}
  end

  defp broadcast(message) do
    # broadcast_from: our own guards would drop the echo anyway, but there is
    # no reason to wake ourselves up to do it.
    Phoenix.PubSub.broadcast_from(Ixway.PubSub, self(), topic(), message)
    :ok
  rescue
    ArgumentError -> :ok
  end
end
