defmodule Ixway.Gateway.Utilization do
  @moduledoc """
  What fraction of wall-clock time a backend has actually been busy.

  This is the denominator the amortized on-prem cost divides by, and it
  has to be *measured* rather than configured: capital and idle draw accrue per
  wall-clock hour whether or not anyone is using the box, so cost per request
  is inversely proportional to utilization. That is the whole mechanism behind
  why a cached constant `$/1M` is wrong by 2.5×–36×.

  Busy time is summed from settled requests, against wall-clock elapsed since
  the window opened. Two consequences worth stating:

  - **It can exceed 1.0** on a backend serving concurrent requests, since two
    requests each running a second contribute two busy-seconds in one
    wall-clock second. That is correct for a parallel engine: the box did two
    seconds of work. It is clamped only at the point of use, because a
    utilization above 1 makes the amortized cost *lower*, which is the true
    answer for hardware doing more work per hour.
  - **It is a rolling window, not all history.** A box that was busy last month
    and idle today should report today's number, or the cost report describes a
    machine that no longer exists.

  ## Busy time is cluster-wide, because the box is

  On a k-node cluster sharing one backend, a window fed only by the local
  Writer's settlements sees ~1/k of the box's true busy time, so the amortized
  cost in the ledger is overstated ~k×. So every
  `observe/2` also accrues into a pending-delta counter that
  `Ixway.Gateway.FleetDepth` flushes cluster-wide about once a second —
  coalesced, never per settlement — and peers fold what they receive into
  their own window via `fold_remote/2`. Folding goes into the window only,
  never back into pending, so a delta cannot echo around the cluster. A lost
  delta under-counts remote busy time, which fails in the direction the
  node-local design already did — never worse.
  """

  @table __MODULE__.Windows
  @pending __MODULE__.PendingDeltas

  # Long enough that a handful of requests do not swing it, short enough to
  # follow a real change in how hard the box is being worked.
  @window_ms :timer.minutes(30)

  # Below this, the sample is too short to divide by: a single request in the
  # first second of a window would imply ~100% utilization and drive the
  # amortized cost to nearly the marginal one.
  @min_elapsed_ms :timer.seconds(60)

  @typedoc "Busy fraction of wall-clock, or `:unknown` before there is enough window."
  @type observation :: float() | :unknown

  @doc false
  @spec ensure_table() :: :ok
  def ensure_table do
    # Read per priced request on the amortized-cost path, written once per
    # settlement — optimize for both sides.
    create(@table)
    create(@pending)
    :ok
  end

  defp create(name) do
    :ets.new(name, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Adds one settled request's busy time to `backend_id`'s window.

  Called from the observation plane, never the request path.
  """
  @spec observe(backend_id :: String.t(), busy_ms :: non_neg_integer()) :: :ok
  def observe(backend_id, busy_ms)
      when is_binary(backend_id) and is_integer(busy_ms) and busy_ms >= 0 do
    add_to_window(backend_id, busy_ms)
    accumulate_pending(backend_id, busy_ms)
    :ok
  end

  @doc """
  Folds a *remote* node's busy-ms delta into this node's window.

  Called by `Ixway.Gateway.FleetDepth` when a peer's coalesced delta arrives.
  Deliberately does not touch the pending accumulator: re-broadcasting what a
  peer told us would echo deltas around the cluster forever.
  """
  @spec fold_remote(backend_id :: String.t(), busy_ms :: non_neg_integer()) :: :ok
  def fold_remote(backend_id, busy_ms)
      when is_binary(backend_id) and is_integer(busy_ms) and busy_ms >= 0 do
    add_to_window(backend_id, busy_ms)
  end

  @doc """
  Drains the pending busy-ms deltas accumulated since the last drain.

  One `:ets.take` per backend, so a settlement racing the drain lands its
  delta in either this flush or the next — never lost, never doubled.
  """
  @spec take_pending() :: %{optional(String.t()) => pos_integer()}
  def take_pending do
    for {backend_id, _pending} <- :ets.tab2list(@pending),
        [{^backend_id, busy_ms}] <- [:ets.take(@pending, backend_id)],
        busy_ms > 0,
        into: %{} do
      {backend_id, busy_ms}
    end
  rescue
    ArgumentError -> %{}
  end

  defp add_to_window(backend_id, busy_ms) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, backend_id) do
      [{^backend_id, opened_at, busy}] when now - opened_at < @window_ms ->
        :ets.insert(@table, {backend_id, opened_at, busy + busy_ms})

      _expired_or_missing ->
        # Roll the window rather than decay it: the arithmetic stays obvious to
        # anyone auditing a cost report, which matters more here than smoothness.
        :ets.insert(@table, {backend_id, now, busy_ms})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp accumulate_pending(_backend_id, 0), do: :ok

  defp accumulate_pending(backend_id, busy_ms) do
    :ets.update_counter(@pending, backend_id, busy_ms, {backend_id, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  The observed busy fraction for `backend_id`.

  `:unknown` until the window is long enough to divide by — a confident
  utilization derived from three seconds of observation would produce a
  confident cost that is wrong by orders of magnitude.
  """
  @spec observed(backend_id :: String.t()) :: observation()
  def observed(backend_id) when is_binary(backend_id) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, backend_id) do
      [{^backend_id, opened_at, busy}] when now - opened_at < @window_ms ->
        elapsed = now - opened_at
        if elapsed >= @min_elapsed_ms, do: busy / elapsed, else: :unknown

      _ ->
        :unknown
    end
  rescue
    ArgumentError -> :unknown
  end

  @doc false
  @spec put_window(backend_id :: String.t(), elapsed_ms :: integer(), busy_ms :: integer()) :: :ok
  def put_window(backend_id, elapsed_ms, busy_ms) do
    opened_at = System.monotonic_time(:millisecond) - elapsed_ms
    :ets.insert(@table, {backend_id, opened_at, busy_ms})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  @spec reset() :: :ok
  def reset do
    clear(@table)
    clear(@pending)
    :ok
  end

  defp clear(name) do
    :ets.delete_all_objects(name)
    :ok
  rescue
    ArgumentError -> :ok
  end
end
