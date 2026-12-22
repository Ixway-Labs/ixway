defmodule Ixway.Gateway.SubscriptionQuota do
  @moduledoc """
  Expiring subscription observations and peer-coherent failure cooldowns.
  Background projection repairs missed messages; no inference calls Postgres.
  Round robin advances atomically per intent per gateway, with independent node
  offsets. It is request fairness on each gateway, not a global quota reservation.
  """
  use GenServer
  @table :ixway_subscription_quota
  @blocks :ixway_subscription_blocks
  @turns :ixway_subscription_turns
  @topic "ixway:subscriptions"

  @doc "Starts the local quota, temporary block and pool rotation tables."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Returns the PubSub topic for subscription observations and blocks."
  @spec topic() :: String.t()
  def topic, do: @topic

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    :ets.new(@blocks, [:named_table, :public, :set, write_concurrency: true])
    :ets.new(@turns, [:named_table, :public, :set, write_concurrency: true])
    Phoenix.PubSub.subscribe(Ixway.PubSub, @topic)
    Process.send_after(self(), :prune, 60_000)
    {:ok, nil}
  end

  @doc "Stores a quota observation against the connection's current credential identity."
  @spec put(String.t(), String.t(), map()) :: :ok
  def put(id, identity, quota), do: GenServer.call(__MODULE__, {:put, id, identity, quota})
  @impl true
  def handle_call({:put, id, identity, quota}, _, state) do
    old = lookup(id, identity)

    if is_nil(old) or old["observed_at"] <= quota["observed_at"],
      do: :ets.insert(@table, {id, identity, quota, System.monotonic_time(:millisecond) + 90_000})

    {:reply, :ok, state}
  end

  @doc "Reads a matching observation only while its local lease is fresh."
  @spec lookup(String.t(), String.t()) :: map() | nil
  def lookup(id, identity) do
    case :ets.lookup(@table, id) do
      [{^id, ^identity, quota, deadline}] ->
        if deadline > System.monotonic_time(:millisecond), do: quota

      _ ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Records and announces a temporary block for a recognized upstream failure."
  @spec block(String.t(), String.t(), integer()) :: :ok
  def block(id, identity, status) when status in [401, 403, 429, 500, 502, 503, 504, 529] do
    until = System.system_time(:second) + 60
    event = {id, identity, until}
    restore_block(event)
    Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {:subscription_block, event})
    :ok
  end

  def block(_, _, _), do: :ok

  @doc "Restores a block using its original expiry."
  @spec restore_block(tuple()) :: :ok
  def restore_block({id, identity, until}) do
    # Max, not arrival order: a delayed peer notification cannot shorten a block.
    :ets.insert_new(@blocks, {{id, identity}, until})

    :ets.select_replace(@blocks, [
      {{{id, identity}, :"$1"}, [{:<, :"$1", until}], [{:const, {{id, identity}, until}}]}
    ])

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Checks whether a connection identity still has an active block."
  @spec blocked?(String.t(), String.t()) :: boolean()
  def blocked?(id, identity) do
    case :ets.lookup(@blocks, {id, identity}) do
      [{_, until}] -> until > System.system_time(:second)
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  @doc "Advances the local round-robin cursor for an intent and returns a zero-based member index."
  @spec next(String.t(), pos_integer()) :: non_neg_integer()
  def next(intent, count) do
    seed = :erlang.phash2(node(), count)
    rem(:ets.update_counter(@turns, intent, {2, 1}, {intent, seed}) - 1, count)
  end

  @impl true
  def handle_info({:subscription_block, event}, state) do
    restore_block(event)
    {:noreply, state}
  end

  def handle_info({:subscription_observed, _}, state), do: {:noreply, state}

  def handle_info(:prune, state) do
    :ets.select_delete(@blocks, [
      {{:_, :"$1"}, [{:<, :"$1", System.system_time(:second)}], [true]}
    ])

    :ets.select_delete(@table, [
      {{:_, :_, :_, :"$1"}, [{:<, :"$1", System.monotonic_time(:millisecond)}], [true]}
    ])

    configured = MapSet.new(Enum.map(Ixway.Gateway.Registry.intents(), & &1.name))

    for {intent, _} <- :ets.tab2list(@turns),
        not MapSet.member?(configured, intent),
        do: :ets.delete(@turns, intent)

    Process.send_after(self(), :prune, 60_000)
    {:noreply, state}
  end
end
