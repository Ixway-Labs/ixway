defmodule Ixway.RateLimiter do
  @moduledoc """
  Hammer's node-local ETS fixed-window engine and supervised expiry.

  Namespaced keys keep unrelated policies independent. `hit/4` is Hammer's
  ordinary attempt counter. `reserve/5` counts only accepted work and permits
  an explicit window: gateway settlement and peer deltas must address the
  request's UTC minute, even after it has ended. Expiry timestamps in this
  shared table are wall-clock ms. Execution ingestion owns a separate table
  and expires its monotonic-second windows with its queue owner.

  The small extensions below use Hammer's ETS entry format and atomic counter
  primitive. They add rollback and upward reconciliation, which Hammer's
  public fixed-window API does not provide. The ETS backend avoids relying on
  private atomic references for these operations. Durable authentication and
  monetary reservations are separate contracts; this table cannot grant them.
  """
  @behaviour Hammer

  alias Hammer.ETS
  alias Hammer.ETS.FixWindow

  @table __MODULE__

  @doc "Defines the supervised fixed-window counter store."
  @spec child_spec(opts :: keyword()) :: Supervisor.child_spec()
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc "Starts the local ETS limiter and its periodic cleanup."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts) do
    ETS.start_link(
      Keyword.merge(opts, table: @table, algorithm: __MODULE__, clean_period: 60_000)
    )
  end

  @doc false
  @spec ets_opts() :: list()
  def ets_opts do
    Enum.map(FixWindow.ets_opts(), fn
      {:write_concurrency, _} -> {:write_concurrency, :auto}
      option -> option
    end)
  end

  @doc false
  @spec clean(config :: ETS.config()) :: non_neg_integer()
  def clean(config), do: FixWindow.clean(config)

  @doc "Names the shared table for window counters and temporary refusal records."
  @spec table() :: atom()
  def table, do: @table

  @impl Hammer
  @spec hit(
          key :: term(),
          scale :: pos_integer(),
          limit :: pos_integer(),
          increment :: non_neg_integer()
        ) ::
          {:allow, non_neg_integer()} | {:deny, non_neg_integer()}
  def hit(key, scale, limit, increment \\ 1),
    do: FixWindow.hit(@table, key, scale, limit, increment)

  @doc "Reserves accepted work in an explicit window, rolling back a refused increment."
  @spec reserve(
          key :: term(),
          window :: integer(),
          expires_at :: integer(),
          limit :: pos_integer(),
          increment :: non_neg_integer()
        ) :: boolean()
  def reserve(key, window, expires_at, limit, increment \\ 1) do
    reserve_in(@table, key, window, expires_at, limit, increment)
  end

  @doc "The same Hammer reservation in a caller-owned table and clock domain."
  @spec reserve_in(
          table :: :ets.table(),
          key :: term(),
          window :: integer(),
          expires_at :: integer(),
          limit :: pos_integer(),
          increment :: non_neg_integer()
        ) ::
          boolean()
  def reserve_in(table, key, window, expires_at, limit, increment) do
    count = ETS.update_counter(table, {key, window}, increment, expires_at)

    if count <= limit do
      true
    else
      ETS.update_counter(table, {key, window}, -increment, expires_at)
      false
    end
  end

  @doc "Adds a settlement, peer delta or rollback to the specified window."
  @spec add(key :: term(), window :: integer(), expires_at :: integer(), increment :: integer()) ::
          integer()
  def add(key, window, expires_at, increment),
    do: ETS.update_counter(@table, {key, window}, increment, expires_at)

  @doc "Reads the counter for an explicit window without reserving a request."
  @spec count(key :: term(), window :: integer()) :: non_neg_integer()
  def count(key, window), do: :ets.lookup_element(@table, {key, window}, 2, 0)

  @doc "Heals a counter upward without overwriting concurrent admissions or settlements."
  @spec raise_floor(
          key :: term(),
          window :: integer(),
          expires_at :: integer(),
          floor :: non_neg_integer()
        ) :: :ok
  def raise_floor(key, window, expires_at, floor) do
    shortfall = max(floor - count(key, window), 0)
    # Add the sampled shortfall rather than setting an absolute count. Work
    # arriving after the read remains counted. Normal sweeps are coalesced;
    # overlapping manual heals can conservatively overcount, never reopen.
    if shortfall > 0, do: add(key, window, expires_at, shortfall)
    :ok
  end

  @doc "A cached refusal only denies; it never supplies positive authorization."
  @spec blocked?(key :: term(), now_ms :: integer()) :: boolean()
  def blocked?(key, now_ms) do
    case :ets.lookup(@table, {{:blocked, key}, 0}) do
      [{_, _, expires_at}] -> now_ms < expires_at
      [] -> false
    end
  end

  @doc "Caches a refusal until the supplied millisecond deadline."
  @spec block_until(key :: term(), expires_at :: integer()) :: :ok
  def block_until(key, expires_at) do
    :ets.insert(@table, {{{:blocked, key}, 0}, 1, expires_at})
    :ok
  end
end
