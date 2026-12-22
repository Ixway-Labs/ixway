defmodule Ixway.Shape.Cache do
  @moduledoc """
  The memo of shaping verdicts, keyed by content hash and family list.

  An accelerator only. A tool result from turn 3 is re-sent on every later
  turn, so the same bytes reach `Ixway.Shape` many times per session; the
  memo saves the family work, never the answer — a miss recomputes the
  identical verdict, because the verdict is a pure function of the key.
  Clearing the table changes nothing about what goes upstream, and the
  determinism test clears it between turns to prove that.

  A public ETS table owned by this process, swept on an interval: entries
  older than the TTL are dropped, and a table past either cap is emptied
  outright rather than grown — a memo that cannot lose entries is a leak with
  a nicer name.

  ## Two caps, because entries are not the size of the thing

  An entry count bounded the table and not the memory: a shaped verdict
  carries the *replacement binary*, up to the per-block ceiling, so 50,000
  entries is anywhere from a few megabytes to a few gigabytes. `bytes/0`
  totals what the values actually hold and the sweep enforces a cap on it.

  The total is kept in a `:counters` ref rather than read from ETS, because
  `:ets.info(table, :memory)` does **not** account refc binary payloads —
  measured, a table holding 12.8MB of 128KB binaries reports fewer bytes
  than one holding 5KB of short ones. A cap built on it would never fire.
  Writes only ever add to the counter, so the sweep recomputes the exact
  total once per pass to correct for keys that were overwritten.
  """

  use GenServer

  alias Ixway.Shape.Breaker

  @table :ixway_shape_cache
  @default_ttl_ms :timer.minutes(30)
  @default_sweep_ms :timer.minutes(1)
  @default_max_entries 50_000
  # An eighth of the sustained lane's 550MB RSS ceiling, and the payload only
  # — per-entry ETS overhead sits on top. Large enough that a busy node keeps
  # its working set, small enough that the memo is never the reason a node is
  # short of memory, and small enough to be worth stating rather than
  # discovering.
  @default_max_bytes 64 * 1024 * 1024

  @counter {__MODULE__, :bytes}

  @type key :: term()

  @typedoc """
  A block's shaping verdict, keyed by `{:verdict, content_hash, families}`.
  A lossy verdict carries the originals its markers redeem to, so a memo hit
  can re-put them on every turn.
  """
  @type verdict ::
          :unchanged
          | {:shaped, atom(), binary()}
          | {:shaped, atom(), binary(), Ixway.Shape.Family.originals()}

  @typedoc "A block text's classification, keyed by `{:detect, text_hash}`."
  @type detection :: Ixway.Shape.Classify.family()

  @typedoc "Anything the memo holds. The key namespace says which."
  @type value :: verdict() | detection()

  @doc "Starts the node-local store for shaping verdicts and the circuit breaker."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Looks a memoized value up."
  @spec get(key()) :: {:ok, value()} | :miss
  def get(key) do
    case :ets.lookup(@table, key) do
      [{^key, verdict, _at, _bytes}] -> {:ok, verdict}
      [] -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @doc "Records a memoized value."
  @spec put(key(), value()) :: :ok
  def put(key, verdict) do
    bytes = weight(verdict)
    :ets.insert(@table, {key, verdict, System.monotonic_time(:millisecond), bytes})
    :counters.add(counter(), 1, bytes)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # What a verdict costs to hold. Only a shaped one carries a payload; the
  # detection and `:unchanged` verdicts are atoms, and the key's own hash is
  # a fixed 32 bytes that the entry overhead below covers.
  @entry_overhead 64
  defp weight({:shaped, _family, replacement}), do: @entry_overhead + byte_size(replacement)

  defp weight({:shaped, _family, replacement, originals}),
    do:
      @entry_overhead + byte_size(replacement) +
        Enum.sum(Enum.map(originals, fn {_m, o} -> byte_size(o) end))

  defp weight(_atom_verdict), do: @entry_overhead

  @doc "Empties the memo. Safe at any time; the next request recomputes."
  @spec clear() :: :ok
  def clear do
    :ets.delete_all_objects(@table)
    :counters.put(counter(), 1, 0)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Empties the memo. `Ixway.GlobalState` calls this by name.

  Plain ETS rather than a `GenServer.call`, for the same reason
  `Ixway.Shape.Breaker.reset/0` is: a test that never started the tree still
  has to be able to leave a clean table behind it.
  """
  @spec reset() :: :ok
  def reset, do: clear()

  @doc "How many verdicts are held."
  @spec size() :: non_neg_integer()
  def size do
    :ets.info(@table, :size)
  rescue
    ArgumentError -> 0
  end

  @doc "How many bytes those verdicts hold, by the cap's own accounting."
  @spec bytes() :: non_neg_integer()
  def bytes, do: max(:counters.get(counter(), 1), 0)

  # Created on first use and kept in `:persistent_term`, like the breaker's:
  # `put/2` runs inside the fail-open task, so the total must be lock-free.
  defp counter do
    case :persistent_term.get(@counter, nil) do
      nil ->
        ref = :counters.new(1, [:write_concurrency])
        :persistent_term.put(@counter, ref)
        ref

      ref ->
        ref
    end
  end

  @impl true
  def init(opts) do
    Breaker.init()

    :ets.new(@table, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    :counters.put(counter(), 1, 0)

    state = %{
      ttl_ms: Keyword.get(opts, :ttl_ms, @default_ttl_ms),
      sweep_ms: Keyword.get(opts, :sweep_ms, @default_sweep_ms),
      max_entries: Keyword.get(opts, :max_entries, @default_max_entries),
      max_bytes: Keyword.get(opts, :max_bytes, @default_max_bytes)
    }

    Process.send_after(self(), :sweep, state.sweep_ms)
    {:ok, state}
  end

  @impl true
  def handle_call(:ensure_breaker, _from, state), do: {:reply, Breaker.init(), state}

  @impl true
  def handle_info(:sweep, state) do
    sweep(state)
    Process.send_after(self(), :sweep, state.sweep_ms)
    {:noreply, state}
  end

  @doc """
  One sweep pass under the given limits — what the timer calls, and the only
  way a test can drive the caps without reaching into the process's state.
  """
  @spec sweep(%{
          ttl_ms: integer(),
          max_entries: non_neg_integer(),
          max_bytes: non_neg_integer()
        }) :: :ok
  def sweep(%{ttl_ms: ttl_ms, max_entries: max_entries, max_bytes: max_bytes}) do
    if :ets.info(@table, :size) > max_entries or bytes() > max_bytes do
      clear()
    else
      cutoff = System.monotonic_time(:millisecond) - ttl_ms
      # The row is {key, verdict, inserted_at, bytes}: the match spec has to
      # carry all four or it silently matches nothing and the TTL stops.
      :ets.select_delete(@table, [{{:_, :_, :"$1", :_}, [{:<, :"$1", cutoff}], [true]}])
      recount()
    end

    :ok
  end

  # `put/2` only ever adds, so a key written twice is counted twice and a key
  # the TTL dropped is still counted. Once a pass, the exact total replaces
  # the running one; between passes the counter can only over-state, which
  # makes the cap fire early rather than late.
  defp recount do
    total =
      :ets.foldl(fn {_key, _verdict, _at, bytes}, acc -> acc + bytes end, 0, @table)

    :counters.put(counter(), 1, total)
  end
end
