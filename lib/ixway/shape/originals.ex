defmodule Ixway.Shape.Originals do
  @moduledoc """
  The originals store: the bytes a lossy family replaced, held per node in
  ETS for as long as the conversation keeps sending the block, and handed
  back through `ixway_retrieve` to the key that shaped them.

  A public ETS table owned by this process, the `Ixway.Shape.Cache` pattern
  — with the opposite policy where the two differ, because the memo is an
  accelerator and this is the only handle on real bytes:

  - **A put refreshes.** The client resends its original tool results on
    every turn, so a shaped block is re-put each turn and `put_at` moves
    with it. The TTL measures time since the block was *last seen*, not
    since it was first shaped: a live conversation never loses an original
    and an abandoned one is swept a TTL later.
  - **Caps refuse, never evict.** Past `max_entries` or `max_bytes` a *new*
    put answers `{:error, :full}` and the shaping stage forwards the
    client's bytes for that block this turn. Evicting would strand a marker
    already upstream; refusing costs one prompt-cache miss and heals itself
    once the sweep frees room. The sweep is TTL-only for the same reason.
  - **Identity is checked at the door.** A marker that is not
    `Marker.id/1` of the bytes is refused, so nothing the store holds can
    redeem to something other than what its marker names.
  - **Authorization is per key.** The owner set is the virtual keys whose
    requests shaped these bytes; `fetch/2` answers only an owner, and a
    miss and a refusal read the same.

  - **Cross-node reads are read-through on a miss.** The table is per node,
    but the model's `ixway_retrieve` call is a separate request a balancer
    may land anywhere, so `fetch/2` reads this node's table and, only on a
    local miss, asks the connected peers —
    `:erpc.multicall(Node.list(), __MODULE__, :fetch_local, …)`
    under a short timeout, first `{:ok, {:ok, bytes}}` wins, every other
    reply and every timeout is a miss. Retrieval is **off the hot path**:
    it is its own request read from ETS, and no proxied request waits on
    it, which is what makes the fan-out affordable. Unclustered it costs
    nothing beyond the local lookup, because `Node.list()` is empty.
    `fetch_local/2` is the erpc target and is public for that reason.
  """

  use GenServer

  alias Ixway.Shape.Marker

  @table :ixway_shape_originals
  @default_ttl_ms :timer.minutes(30)
  @default_sweep_ms :timer.minutes(1)
  @default_max_entries 10_000
  # Originals, not verdicts: whole blocks up to the 128KB cap. Four times the
  # memo's budget, still well under the sustained lane's RSS ceiling.
  @default_max_bytes 256 * 1024 * 1024
  # The cross-node read-through's budget. Long enough for an ETS lookup and
  # two hops on any network a cluster of gateways shares, short enough that a
  # partitioned peer costs the model one visible pause and not a stalled tool
  # call. Nothing on the request path waits on it.
  @fanout_timeout_ms 200

  # Cold inserts reserve one entry and its bytes atomically before touching
  # ETS, so concurrent first-seen blocks cannot race past either cap. Existing
  # entries do not reserve again; their owner set and timestamp are updated by
  # compare-and-replace below.
  @counter {__MODULE__, :counts_v2}
  @entries_index 1
  @bytes_index 2
  @limits {__MODULE__, :limits}

  @type owner :: String.t()
  @type limits :: %{
          :max_entries => non_neg_integer(),
          :max_bytes => non_neg_integer(),
          optional(:ttl_ms) => integer()
        }

  @doc "Starts local retention of original bytes replaced during lossy shaping."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Stores `original` under `marker` for `owner`.

  `:ok` only once the entry is readable back; `{:error, :identity}` when the
  marker is not the hash of the bytes, `{:error, :full}` when a cap binds
  and the marker is not already held, `{:error, :unavailable}` when the
  table does not exist.
  """
  @spec put(Marker.id(), binary(), owner()) :: :ok | {:error, :identity | :full | :unavailable}
  def put(marker, original, owner) when is_binary(original) and is_binary(owner) do
    if Marker.identifies?(marker, original) do
      store(marker, original, owner)
    else
      {:error, :identity}
    end
  end

  defp store(marker, original, owner) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, marker) do
      [{^marker, _bytes, _owners, _at} = entry] ->
        refresh(entry, original, owner, now)

      [] ->
        insert_new(marker, original, owner, now)
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  # The table is public because reads and warm writes are on request tasks.
  # A plain lookup/MapSet.put/insert loses owners when two keys refresh the
  # same content concurrently: both read the old owner set and the last write
  # wins. Match the whole row and replace it atomically; a competing refresh
  # retries from the row it actually left behind, so owner sets only grow.
  defp refresh({marker, bytes, owners, at}, original, owner, now) do
    if bytes == original do
      replacement = {marker, bytes, MapSet.put(owners, owner), now}

      case :ets.select_replace(@table, [
             {{marker, :"$1", :"$2", :"$3"},
              [
                {:"=:=", :"$1", {:const, bytes}},
                {:"=:=", :"$2", {:const, owners}},
                {:"=:=", :"$3", at}
              ], [{:const, replacement}]}
           ]) do
        1 -> :ok
        0 -> store(marker, original, owner)
      end
    else
      # A 96-bit marker collision must fail closed rather than authorize the
      # new owner to retrieve different bytes under the same handle.
      {:error, :identity}
    end
  end

  defp insert_new(marker, original, owner, now) do
    incoming = byte_size(original)

    with :ok <- reserve(incoming) do
      try do
        if :ets.insert_new(@table, {marker, original, MapSet.new([owner]), now}) do
          :ok
        else
          release(incoming)
          store(marker, original, owner)
        end
      rescue
        ArgumentError ->
          release(incoming)
          {:error, :unavailable}
      end
    end
  end

  @doc """
  The original for `marker`, if `owner` shaped it — this node's table
  first, then the cluster's on a miss.

  The read-through is bounded by `#{@fanout_timeout_ms}ms` and answers
  `:error` for everything that is not a peer's hit, so a slow, unreachable
  or older node degrades to a miss rather than delaying the tool call.
  """
  @spec fetch(Marker.id(), owner()) :: {:ok, binary()} | :error
  def fetch(marker, owner) do
    case fetch_local(marker, owner) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> fetch_remote(marker, owner)
    end
  end

  defp fetch_remote(marker, owner) do
    case Node.list() do
      [] ->
        :error

      peers ->
        peers
        |> :erpc.multicall(__MODULE__, :fetch_local, [marker, owner], @fanout_timeout_ms)
        |> first_hit()
    end
  end

  # `:erpc.multicall/5` never raises: a down node, a peer without the module
  # and a timeout all arrive as a reply this ignores.
  defp first_hit(replies) do
    Enum.find_value(replies, :error, fn
      {:ok, {:ok, bytes}} -> {:ok, bytes}
      _miss_or_failure -> nil
    end)
  end

  @doc "The local-table read, and the target the cross-node read-through calls on each peer."
  @spec fetch_local(Marker.id(), owner()) :: {:ok, binary()} | :error
  def fetch_local(marker, owner) when is_binary(marker) and is_binary(owner) do
    case :ets.lookup(@table, marker) do
      [{^marker, bytes, owners, _at}] ->
        if MapSet.member?(owners, owner), do: {:ok, bytes}, else: :error

      [] ->
        :error
    end
  rescue
    ArgumentError -> :error
  end

  def fetch_local(_marker, _owner), do: :error

  @doc "When `marker` was last put, in monotonic milliseconds; `nil` when not held."
  @spec put_at(Marker.id()) :: integer() | nil
  def put_at(marker) do
    case :ets.lookup(@table, marker) do
      [{^marker, _bytes, _owners, at}] -> at
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "How many originals are held."
  @spec size() :: non_neg_integer()
  def size do
    :ets.info(@table, :size)
  rescue
    ArgumentError -> 0
  end

  @doc "How many bytes they hold, by the cap's own accounting."
  @spec bytes() :: non_neg_integer()
  def bytes, do: max(:atomics.get(counter(), @bytes_index), 0)

  @doc "Empties the store. `Ixway.GlobalState` calls this by name; a marker upstream is stranded by it, which is why nothing but a test does."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :atomics.put(counter(), @entries_index, 0)
    :atomics.put(counter(), @bytes_index, 0)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Replaces the caps a put is checked against — for tests that drive the refusal."
  @spec limit(limits()) :: :ok
  def limit(%{max_entries: _, max_bytes: _} = limits) do
    :persistent_term.put(@limits, Map.take(limits, [:max_entries, :max_bytes]))
  end

  # Reserve before `insert_new/2`. Under contention a reservation may be
  # refused conservatively because another caller is between reserve and
  # insert, but no successful put can cross a cap. A refused block is sent
  # unchanged and retries on the next turn, which is the store's contract.
  defp reserve(incoming) do
    %{max_entries: max_entries, max_bytes: max_bytes} = :persistent_term.get(@limits, defaults())

    entries = :atomics.add_get(counter(), @entries_index, 1)
    bytes = :atomics.add_get(counter(), @bytes_index, incoming)

    if entries <= max_entries and bytes <= max_bytes do
      :ok
    else
      release(incoming)
      {:error, :full}
    end
  end

  defp release(bytes) do
    :atomics.sub(counter(), @entries_index, 1)
    :atomics.sub(counter(), @bytes_index, bytes)
    :ok
  end

  defp defaults, do: %{max_entries: @default_max_entries, max_bytes: @default_max_bytes}

  # Like the memo's: process-independent, because `put/3` runs inside the
  # fail-open task. Atomics give cold inserts a cap reservation without making
  # every warm re-put queue behind this GenServer.
  defp counter do
    case :persistent_term.get(@counter, nil) do
      nil ->
        ref = :atomics.new(2, signed: true)
        :persistent_term.put(@counter, ref)
        ref

      ref ->
        ref
    end
  end

  @impl true
  def init(opts) do
    :ets.new(@table, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    :atomics.put(counter(), @entries_index, 0)
    :atomics.put(counter(), @bytes_index, 0)

    limit(%{
      max_entries: Keyword.get(opts, :max_entries, @default_max_entries),
      max_bytes: Keyword.get(opts, :max_bytes, @default_max_bytes)
    })

    state = %{
      ttl_ms: Keyword.get(opts, :ttl_ms, @default_ttl_ms),
      sweep_ms: Keyword.get(opts, :sweep_ms, @default_sweep_ms)
    }

    Process.send_after(self(), :sweep, state.sweep_ms)
    {:ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep(state)
    Process.send_after(self(), :sweep, state.sweep_ms)
    {:noreply, state}
  end

  @doc """
  One TTL pass: entries not put within `ttl_ms` are dropped. The caps are
  not consulted — a store past them refuses new puts and is never emptied.
  """
  @spec sweep(%{:ttl_ms => integer(), optional(atom()) => term()}) :: :ok
  def sweep(%{ttl_ms: ttl_ms}) do
    cutoff = System.monotonic_time(:millisecond) - ttl_ms

    # Select the whole stale row, then delete that exact version. A concurrent
    # refresh changes the row and makes `select_delete/2` return zero, so the
    # sweep cannot remove an original that was just seen. Decrement the cap
    # reservation only for the version actually removed; recounting the whole
    # table would race with concurrent inserts and could forget their bytes.
    @table
    |> :ets.select([{{:"$1", :"$2", :"$3", :"$4"}, [{:<, :"$4", cutoff}], [:"$_"]}])
    |> Enum.each(fn {marker, bytes, owners, at} ->
      case :ets.select_delete(@table, [
             {{marker, :"$1", :"$2", :"$3"},
              [
                {:"=:=", :"$1", {:const, bytes}},
                {:"=:=", :"$2", {:const, owners}},
                {:"=:=", :"$3", at}
              ], [true]}
           ]) do
        1 -> release(byte_size(bytes))
        0 -> :ok
      end
    end)

    :ok
  end
end
