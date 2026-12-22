defmodule Ixway.Shape.Sessions do
  @moduledoc """
  Which arm each live session is on, decided at its first request and kept
  for its life — the mechanism behind sticky arm assignment.

  The operator's switches change; a session must not. Turning shaping
  **on**, or changing the family allowlist, applies to sessions that start
  afterwards, because every flip is a guaranteed prompt-cache bust and a
  corrupted measurement. Turning it **off** is a kill switch and applies
  immediately — one bust per live session is the price of an emergency
  stop — and `Ixway.Shape` enforces that above this table: a recorded
  `:shape` arm is overridden by the switch being off, but the record stays,
  so a session that was shaping resumes when the switch comes back on. A
  session first seen while the switch was off was recorded passthrough and
  stays so.

  A per-node ETS table of `{session_id, arm, families, last_seen_ms}`,
  swept on an interval. Per node on purpose: a session pinned to one node by
  its client sees one answer; a session that drifts between nodes across an
  operator change is exactly what `mix ixway.audit`'s "shaping arm
  stickiness" check exists to report.
  """

  use GenServer

  @table :ixway_shape_sessions
  @default_ttl_ms :timer.hours(24)
  @default_sweep_ms :timer.minutes(5)

  @type arm :: :shape | :passthrough
  @type decision :: {arm(), [module()]}

  @doc "Starts the local store that keeps a live session on its assigned shaping arm."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The session's recorded decision, or `decide.()` recorded now if this is
  the session's first request on this node. Touches the session's
  last-seen on every call so a long conversation is never swept mid-life.
  """
  @spec resolve(session_id :: String.t(), decide :: (-> decision())) :: decision()
  def resolve(session_id, decide) when is_binary(session_id) and is_function(decide, 0) do
    resolve_at(session_id, decide, System.monotonic_time(:millisecond))
  end

  @doc false
  @spec resolve_at(session_id :: String.t(), decide :: (-> decision()), now_ms :: integer()) ::
          decision()
  def resolve_at(session_id, decide, now)
      when is_binary(session_id) and is_function(decide, 0) and is_integer(now) do
    case :ets.lookup(@table, session_id) do
      [{^session_id, arm, families, _seen}] ->
        :ets.update_element(@table, session_id, {4, now})
        {arm, families}

      [] ->
        {arm, families} = decision = decide.()
        # insert_new: a concurrent first request on the same session wins
        # or loses atomically; both then read one record.
        :ets.insert_new(@table, {session_id, arm, families, now})
        decision
    end
  rescue
    # No table (a bare VM without the tree): decide without recording.
    ArgumentError -> decide.()
  end

  @doc "The recorded decision for a session, if any."
  @spec lookup(String.t()) :: {:ok, decision()} | :none
  def lookup(session_id) do
    case :ets.lookup(@table, session_id) do
      [{^session_id, arm, families, _seen}] -> {:ok, {arm, families}}
      [] -> :none
    end
  rescue
    ArgumentError -> :none
  end

  @doc "Forgets one session, so its next request decides afresh."
  @spec forget(String.t()) :: :ok
  def forget(session_id) do
    :ets.delete(@table, session_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Forgets every session. For tests and `Ixway.GlobalState`."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "How many sessions are recorded."
  @spec size() :: non_neg_integer()
  def size do
    :ets.info(@table, :size)
  rescue
    ArgumentError -> 0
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

    state = %{
      ttl_ms: Keyword.get(opts, :ttl_ms, @default_ttl_ms),
      sweep_ms: Keyword.get(opts, :sweep_ms, @default_sweep_ms)
    }

    Process.send_after(self(), :sweep, state.sweep_ms)
    {:ok, state}
  end

  @doc "Forgets every session idle for longer than `ttl_ms`. The sweep timer calls this."
  @spec sweep(ttl_ms :: non_neg_integer()) :: non_neg_integer()
  def sweep(ttl_ms) do
    sweep_at(ttl_ms, System.monotonic_time(:millisecond))
  end

  @doc false
  @spec sweep_at(ttl_ms :: non_neg_integer(), now_ms :: integer()) :: non_neg_integer()
  def sweep_at(ttl_ms, now_ms) do
    cutoff = now_ms - ttl_ms
    :ets.select_delete(@table, [{{:_, :_, :_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
  rescue
    ArgumentError -> 0
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep(state.ttl_ms)
    Process.send_after(self(), :sweep, state.sweep_ms)
    {:noreply, state}
  end
end
