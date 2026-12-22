defmodule Ixway.Gateway.Routing.External.Cache do
  @moduledoc """
  The advisory verdict a session's last settled turn earned from Switchyard
  (ADR-0082 decisions 3-4), read on-path by `Ixway.Gateway.Routing.External`
  and written off-path by a sibling advisory-refresh worker.

  Shaped like `Ixway.Gateway.IntentSessions` — a per-node, named `:set`
  table, swept on an idle TTL — but the value carries more than a pin: the
  target itself, when it was written (`written_at_ms`, monotonic — what the
  advisory worker's own rate-limit check reads, so it can no-op rather than
  hammer Switchyard every turn), and whether it came from the background
  worker (`:advisory`) or a synchronous inline call (`:inline`), which the
  replay records so an operator can tell the two apart.
  """

  use GenServer

  alias Ixway.Gateway.RoutingDecision

  @table :ixway_gateway_routing_external_cache
  @default_ttl_ms :timer.hours(24)
  @default_sweep_ms :timer.minutes(5)

  @type source :: :advisory | :inline

  @doc "Starts the local cache of external routing decisions."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Records the target Switchyard (or an inline call) chose for a session's intent."
  @spec put(
          session_id :: String.t(),
          intent :: String.t(),
          target :: RoutingDecision.target(),
          source :: source()
        ) :: :ok
  def put(session_id, intent, target, source)
      when is_binary(session_id) and is_binary(intent) and source in [:advisory, :inline] do
    :ets.insert(
      @table,
      {{session_id, intent}, target, System.monotonic_time(:millisecond), source}
    )

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "The cached verdict for a session's intent, if one is still live."
  @spec lookup(session_id :: String.t(), intent :: String.t()) ::
          {:ok, target :: RoutingDecision.target(), written_at_ms :: integer(),
           source :: source()}
          | :none
  def lookup(session_id, intent) do
    key = {session_id, intent}

    case :ets.lookup(@table, key) do
      [{^key, target, written_at, source}] -> {:ok, target, written_at, source}
      [] -> :none
    end
  rescue
    ArgumentError -> :none
  end

  @doc """
  How many sessions hold a live verdict for `intent` on this node. For the
  profile editor's readiness check, off the request path: it scans the table.
  """
  @spec count(intent :: String.t()) :: non_neg_integer()
  def count(intent) when is_binary(intent) do
    :ets.select_count(@table, [{{{:_, :"$1"}, :_, :_, :_}, [{:==, :"$1", intent}], [true]}])
  rescue
    ArgumentError -> 0
  end

  @doc "Forgets every cached verdict. For tests and `Ixway.GlobalState`."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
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

  @doc "Drops every verdict written longer than `ttl_ms` ago. The sweep timer calls this."
  @spec sweep(ttl_ms :: non_neg_integer()) :: non_neg_integer()
  def sweep(ttl_ms), do: sweep_at(ttl_ms, System.monotonic_time(:millisecond))

  @doc false
  @spec sweep_at(ttl_ms :: non_neg_integer(), now_ms :: integer()) :: non_neg_integer()
  def sweep_at(ttl_ms, now_ms) do
    cutoff = now_ms - ttl_ms
    :ets.select_delete(@table, [{{:_, :_, :"$1", :_}, [{:<, :"$1", cutoff}], [true]}])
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
