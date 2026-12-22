defmodule Ixway.Gateway.Routing.CacheEvidence do
  @moduledoc """
  Bounded, node-local projection of settled provider cache activity. The
  writer publishes complete successful requests off path; routing reads one
  ETS entry for each already-eligible target. A record is a recent usage
  observation, never proof that the next prompt shares a cacheable prefix.
  """

  use GenServer

  @table :ixway_gateway_cache_evidence
  @ttl_ms :timer.minutes(30)
  @max_entries 100_000

  @doc "Starts the local table and periodic expiry of observed provider cache activity."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    Process.send_after(self(), :sweep, :timer.minutes(5))
    {:ok, %{}}
  end

  @doc "Publish provider-reported read/write activity after ledger commit."
  @spec record_batch([map()]) :: :ok
  def record_batch(rows) do
    now = System.monotonic_time(:millisecond)

    for row <- rows, eligible?(row) do
      usage = row.usage
      key = {row.virtual_key_id, row.session_id, row.backend_id, row.resolved_model}

      if :ets.member(@table, key) or :ets.info(@table, :size) < @max_entries do
        :ets.insert(@table, {key, now, usage["cache_read_tokens"] || 0, writes(usage)})
      end
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Returns recent activity for this tenant/session and concrete target."
  @spec lookup(String.t() | nil, String.t() | nil, map()) :: :none | {:ok, map()}
  def lookup(key_id, session_id, %{backend: backend, model: model})
      when is_binary(key_id) and is_binary(session_id) do
    key = {key_id, session_id, backend, model}

    case :ets.lookup(@table, key) do
      [{^key, at, read, write}] ->
        if System.monotonic_time(:millisecond) - at <= @ttl_ms,
          do: {:ok, %{read_tokens: read, write_tokens: write}},
          else: :none

      [] ->
        :none
    end
  rescue
    ArgumentError -> :none
  end

  def lookup(_key_id, _session_id, _target), do: :none

  @doc "Test reset; each production node starts with an empty projection."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def handle_info(:sweep, state) do
    cutoff = System.monotonic_time(:millisecond) - @ttl_ms
    :ets.select_delete(@table, [{{:_, :"$1", :_, :_}, [{:<, :"$1", cutoff}], [true]}])
    Process.send_after(self(), :sweep, :timer.minutes(5))
    {:noreply, state}
  end

  defp eligible?(row) do
    usage = Map.get(row, :usage)

    identity?(row) and successful?(row) and recent_completion?(row) and
      reported_activity?(usage)
  end

  defp identity?(row),
    do:
      Enum.all?(~w(virtual_key_id session_id backend_id resolved_model)a, fn key ->
        is_binary(Map.get(row, key))
      end)

  defp successful?(row),
    do:
      Map.get(row, :status) in ["ok", "completed"] and
        Map.get(row, :http_status) in 200..299 and
        not Map.get(row, :interrupted, false)

  defp reported_activity?(usage),
    do: is_map(usage) and (positive?(usage["cache_read_tokens"]) or writes(usage) > 0)

  defp recent_completion?(%{completed_at: %DateTime{} = at}) do
    age_ms = DateTime.diff(DateTime.utc_now(), at, :millisecond)
    age_ms >= -5_000 and age_ms <= @ttl_ms
  end

  defp recent_completion?(_row), do: false

  defp writes(usage) do
    Enum.sum(
      for key <- ~w(cache_write_tokens cache_write_5m_tokens cache_write_1h_tokens),
          do: if(positive?(usage[key]), do: usage[key], else: 0)
    )
  end

  defp positive?(value), do: is_integer(value) and value > 0
end
