defmodule Ixway.Gateway.Routing.Classifier.Cache do
  @moduledoc """
  One judge verdict per `(session_id, intent)` — written by the deferred
  worker or by a blocking call's first request, read on-path by
  `Ixway.Gateway.Routing.Classifier` as one ETS lookup while it ranks
  (ADR-0089 decisions 3 and 4).

  Shaped exactly like `Ixway.Gateway.Routing.External.Cache` — a named
  `:set`, swept on an idle TTL — and deliberately *not* that table. Unlike
  the earlier External cache, writes are replicated over the deployment's
  clustered PubSub and a node asks its peers for their live entries at boot.
  The request path still does one local ETS lookup: clustering is paid by the
  writer and cache owner, never by `rank/3`.
  Two things differ and neither is cosmetic. The value here is a **forecast**,
  `{:ok, p_solve}` or `{:error, reason}`, not a target: the replay contract
  is that a replay reproduces the verdict from `p_solve` and the threshold
  alone, and a cached target has already thrown the number away. And the
  source vocabulary is this strategy's call modes, `:deferred` and
  `:blocking`, which `External.Cache.put/4`'s own guard
  (`source in [:advisory, :inline]`) refuses. Sharing the table would have
  meant widening both, which is a change to a shipped module for a caller
  that needs neither of its guarantees.

  ## Failures are cached, on purpose

  ADR-0089 decision 4 pays the judge's latency on a session's first request
  and makes every later turn a memory read. A judge that errors or times out
  must not re-cost that latency on every turn of the session, so the failure
  is written too, and the strategy reads it back as the recorded fallback
  reason it already had. The TTL bounds it; a new session is a new forecast.
  """

  use GenServer

  @table :ixway_gateway_routing_classifier_cache
  @topic "ixway:routing:classifier_cache"
  @default_ttl_ms :timer.hours(24)
  @default_sweep_ms :timer.minutes(5)
  @snapshot_batch_size 64

  @snapshot_match_spec [
    {{:_, :_, :_, :_, :_, :_}, [], [:"$_"]},
    {{:_, :_, :_, :_, :_}, [], [:"$_"]},
    {{:_, :_, :_, :_}, [], [:"$_"]}
  ]

  @type source :: :deferred | :blocking
  @type verdict :: {:ok, float()} | {:error, term()}
  @type entry ::
          {{String.t(), String.t()}, verdict(), ordering_at_ms :: integer(),
           expiry_at_ms :: integer(), source(), atom()}

  @doc "Starts the local owner of classifier evidence used during routing."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  @spec snapshot_batch_size() :: pos_integer()
  def snapshot_batch_size, do: @snapshot_batch_size

  @doc "Records the forecast a judge returned for a session's intent, or the failure it returned instead."
  @spec put(
          session_id :: String.t(),
          intent :: String.t(),
          verdict :: verdict(),
          source :: source()
        ) :: :ok
  def put(session_id, intent, verdict, source)
      when is_binary(session_id) and is_binary(intent) and source in [:deferred, :blocking] do
    written_at = System.system_time(:millisecond)
    put_local(session_id, intent, verdict, written_at, source, node())
    broadcast({:put, session_id, intent, verdict, written_at, source})

    :ok
  end

  @doc "The cached verdict for a session's intent, if one is still live."
  @spec lookup(session_id :: String.t(), intent :: String.t()) ::
          {:ok, verdict(), written_at_ms :: integer(), source :: source()} | :none
  def lookup(session_id, intent) do
    key = {session_id, intent}

    case :ets.lookup(@table, key) do
      [{^key, verdict, written_at, _expiry_at, source, _origin}] ->
        {:ok, verdict, written_at, source}

      [{^key, verdict, written_at, source, _origin}] ->
        {:ok, verdict, written_at, source}

      # A rolling code reload can leave a row written by the pre-replication
      # shape in the table. It remains readable until its ordinary TTL sweep.
      [{^key, verdict, written_at, source}] ->
        {:ok, verdict, written_at, source}

      [] ->
        :none
    end
  rescue
    ArgumentError -> :none
  end

  @doc "Forgets every cached verdict. For tests and `Ixway.GlobalState`."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    broadcast(:reset)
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

    :ok = Phoenix.PubSub.subscribe(Ixway.PubSub, @topic)

    state = %{
      ttl_ms: Keyword.get(opts, :ttl_ms, @default_ttl_ms),
      sweep_ms: Keyword.get(opts, :sweep_ms, @default_sweep_ms)
    }

    send(self(), :request_snapshot)
    Process.send_after(self(), :sweep, state.sweep_ms)
    {:ok, state}
  end

  @doc "Drops every verdict written longer than `ttl_ms` ago. The sweep timer calls this."
  @spec sweep(ttl_ms :: non_neg_integer()) :: non_neg_integer()
  def sweep(ttl_ms), do: sweep_at(ttl_ms, System.system_time(:millisecond))

  @doc false
  @spec sweep_at(ttl_ms :: non_neg_integer(), now_ms :: integer()) :: non_neg_integer()
  def sweep_at(ttl_ms, now_ms) do
    cutoff = now_ms - ttl_ms

    :ets.select_delete(@table, [
      {{:_, :_, :_, :"$1", :_, :_}, [{:<, :"$1", cutoff}], [true]},
      {{:_, :_, :"$1", :_, :_}, [{:<, :"$1", cutoff}], [true]},
      {{:_, :_, :"$1", :_}, [{:<, :"$1", cutoff}], [true]}
    ])
  rescue
    ArgumentError -> 0
  end

  @impl true
  def handle_info(:request_snapshot, state) do
    if peer = snapshot_peer() do
      # A joining cache asks precisely one stable peer; node-up notifications
      # would make every existing cache send the same table independently.
      direct_broadcast(peer, :snapshot_request)
    end

    {:noreply, state}
  end

  def handle_info({__MODULE__, origin, _message}, state) when origin == node(),
    do: {:noreply, state}

  def handle_info(
        {__MODULE__, origin, {:put, session_id, intent, verdict, written_at, source}},
        state
      ) do
    put_local(session_id, intent, verdict, written_at, source, origin)
    {:noreply, state}
  end

  def handle_info({__MODULE__, origin, :reset}, state) when is_atom(origin) do
    :ets.delete_all_objects(@table)
    {:noreply, state}
  end

  def handle_info({__MODULE__, origin, :snapshot_request}, state) when is_atom(origin) do
    send_snapshot(origin, state)
    {:noreply, state}
  end

  def handle_info(
        {__MODULE__, _origin, {:snapshot_batch, _version, entries}},
        state
      )
      when is_list(entries) do
    Enum.each(entries, &put_entry/1)
    {:noreply, state}
  end

  def handle_info({:continue_snapshot, peer, version, continuation}, state) do
    send_snapshot_continuation(peer, version, continuation)
    {:noreply, state}
  end

  def handle_info(:sweep, state) do
    sweep(state.ttl_ms)
    Process.send_after(self(), :sweep, state.sweep_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp put_entry({{session_id, intent}, verdict, written_at, _expiry_at, source, origin}) do
    put_local(session_id, intent, verdict, written_at, source, origin)
  end

  defp put_entry({{session_id, intent}, verdict, written_at, source, origin}) do
    put_local(session_id, intent, verdict, written_at, source, origin)
  end

  defp put_entry({{session_id, intent}, verdict, written_at, source}) do
    put_local(session_id, intent, verdict, written_at, source, node())
  end

  defp put_entry(_malformed), do: :ok

  defp put_local(session_id, intent, verdict, written_at, source, origin)
       when is_binary(session_id) and is_binary(intent) and is_integer(written_at) and
              source in [:deferred, :blocking] and is_atom(origin) do
    key = {session_id, intent}
    expiry_at = min(written_at, System.system_time(:millisecond))
    entry = {key, verdict, written_at, expiry_at, source, origin}

    put_newest(key, entry)
  rescue
    ArgumentError -> :ok
  end

  defp put_local(_session_id, _intent, _verdict, _written_at, _source, _origin), do: :ok

  defp put_newest(key, entry) do
    case :ets.lookup(@table, key) do
      [] ->
        if :ets.insert_new(@table, entry), do: :ok, else: put_newest(key, entry)

      [current] ->
        replace_if_newer(key, current, entry)
    end
  end

  defp replace_if_newer(key, current, entry) do
    if entry_order(current) >= entry_order(entry) do
      :ok
    else
      replace_entry(key, current, entry)
    end
  end

  defp replace_entry(key, current, entry) do
    # A verdict can contain nested tuples and arbitrary failure terms. Keep
    # both rows literal in the match spec and the key bound for a single lookup.
    pattern = put_elem(Tuple.duplicate(:_, tuple_size(current)), 0, key)
    match = {pattern, [{:"=:=", :"$_", {:const, current}}], [{:const, entry}]}

    if :ets.select_replace(@table, [match]) == 1,
      do: :ok,
      else: put_newest(key, entry)
  end

  defp entry_order({_, _, written_at, _expiry_at, _source, origin}), do: {written_at, origin}
  defp entry_order({_, _, written_at, _source, origin}), do: {written_at, origin}
  defp entry_order({_, _, written_at, _source}), do: {written_at, node()}

  defp snapshot_peer do
    if Node.alive?(), do: Node.list() |> Enum.sort() |> List.first()
  end

  defp send_snapshot(peer, state) when is_atom(peer) do
    sweep(state.ttl_ms)
    version = System.unique_integer([:positive, :monotonic])
    send_snapshot_first_batch(peer, version)
  end

  defp send_snapshot_first_batch(peer, version) do
    case :ets.select(@table, @snapshot_match_spec, @snapshot_batch_size) do
      :"$end_of_table" ->
        direct_broadcast(peer, {:snapshot_batch, version, []})

      {entries, :"$end_of_table"} ->
        direct_broadcast(peer, {:snapshot_batch, version, entries})

      {entries, continuation} ->
        direct_broadcast(peer, {:snapshot_batch, version, entries})
        send(self(), {:continue_snapshot, peer, version, continuation})
    end
  rescue
    ArgumentError -> :ok
  end

  defp send_snapshot_continuation(peer, version, continuation) do
    case :ets.select(continuation) do
      :"$end_of_table" ->
        :ok

      {entries, :"$end_of_table"} ->
        direct_broadcast(peer, {:snapshot_batch, version, entries})

      {entries, next_continuation} ->
        direct_broadcast(peer, {:snapshot_batch, version, entries})
        send(self(), {:continue_snapshot, peer, version, next_continuation})
    end
  rescue
    ArgumentError -> :ok
  end

  defp broadcast(message) do
    Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {__MODULE__, node(), message})
  rescue
    _shutdown_race -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp direct_broadcast(target, message) do
    Phoenix.PubSub.direct_broadcast(target, Ixway.PubSub, @topic, {__MODULE__, node(), message})
  rescue
    _shutdown_race -> :ok
  catch
    :exit, _reason -> :ok
  end
end
