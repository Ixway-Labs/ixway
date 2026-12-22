defmodule Ixway.Gateway.Routing.Escalation.Cache do
  @moduledoc """
  Local read-only-for-routing latch projection. The observation plane owns
  durable truth and publishes only escalation entries. Insert-new makes
  duplicate and out-of-order publications monotonic. No idle TTL can silently
  de-escalate a live session. The table keeps at most 100,000 latches until the
  node restarts; it never evicts live evidence. At capacity, existing latches
  remain readable while unseen keys fail open to the router's ordinary
  requested-tier floor rather than pretending the cache has complete coverage.
  A missing or unwarmed table fails open the same way.
  """
  use GenServer
  @table :ixway_escalation_latches
  @default_max_entries 100_000

  @doc "Starts the bounded table of session escalation decisions."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    max_entries = Keyword.get(opts, :max_entries, @default_max_entries)

    if is_integer(max_entries) and max_entries > 0 do
      {:ok, %{count: 0, max_entries: max_entries, saturated: false}}
    else
      {:stop, {:invalid_max_entries, max_entries}}
    end
  end

  @doc "Marks the initial projection ready for routing reads."
  @spec ready() :: :ok
  def ready do
    :ets.insert(@table, {:ready, true})
    :ok
  end

  @doc "Finishes warming only the owner that was present when the scan began."
  @spec ready(pid()) :: :ok
  def ready(owner) when is_pid(owner), do: GenServer.call(owner, :ready)

  @doc "Whether a complete boot/manual projection has finished on this table."
  @spec warmed?() :: boolean()
  def warmed? do
    :ets.member(@table, :ready)
  rescue
    ArgumentError -> false
  end

  @doc "Latches the first escalation evidence for a session, intent and generation."
  @spec put(String.t(), String.t(), String.t(), map()) :: :ok
  def put(session, intent, generation, evidence) do
    GenServer.call(__MODULE__, {:put, {session, intent, generation}, evidence})
  end

  @doc "Checks for a prior escalation within the same session, intent and generation."
  @spec lookup(String.t(), String.t(), String.t()) :: :unavailable | :none | {:ok, map()}
  def lookup(session, intent, generation) do
    table = :ets.whereis(@table)

    if :ets.member(table, :ready) do
      key = {session, intent, generation}

      case :ets.lookup(table, key) do
        [{^key, evidence}] -> {:ok, evidence}
        [] -> missing(table)
      end
    else
      :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  end

  defp missing(table), do: if(:ets.member(table, :saturated), do: :unavailable, else: :none)

  @doc "Test reset; production resets use a new policy epoch."
  @spec reset() :: :ok
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def handle_call(:ready, _from, state) do
    ready()
    {:reply, :ok, state}
  end

  def handle_call({:put, key, evidence}, _from, state) do
    cond do
      :ets.member(@table, key) ->
        {:reply, :ok, state}

      state.count < state.max_entries ->
        true = :ets.insert_new(@table, {key, evidence})
        count = state.count + 1
        saturated = count == state.max_entries
        if saturated, do: :ets.insert(@table, {:saturated, true})
        {:reply, :ok, %{state | count: count, saturated: saturated}}

      true ->
        :ets.insert(@table, {:saturated, true})
        {:reply, :ok, %{state | saturated: true}}
    end
  end

  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, %{state | count: 0, saturated: false}}
  end
end
