defmodule Ixway.PlatformAnalytics.Buffer do
  alias Ixway.Security.Redact

  @moduledoc """
  Bounded node-local, coalesced usage counters. Producers never send a message
  per event or wait for HTTP. At most 10,000 pending increments and 500 optional
  Plausible deliveries survive in memory. Process loss loses these best-effort
  measurements; it cannot lose or modify the separate security journal.

  Flush rechecks primary consent and its generation. Disabling and re-enabling
  collection cannot resurrect queued data from the earlier consent period.
  Nodes independently upsert additive counters in PostgreSQL; there is no
  per-event cluster broadcast or elected singleton.
  """
  use GenServer
  import Ecto.Query
  alias Ixway.PlatformAnalytics.{Policy, Rollup}
  alias Ixway.Repo

  @cells :ixway_platform_usage_cells
  @delivery :ixway_platform_usage_delivery
  @stats :ixway_platform_usage_stats
  @limit 10_000
  @delivery_limit 500
  @doc "Lists the node's counter, delivery and health tables."
  @spec tables() :: [atom()]
  def tables, do: [@cells, @delivery, @stats]

  @doc "Starts the named process that periodically flushes local counters."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    :ets.new(@cells, [:named_table, :set, :public, write_concurrency: true])
    :ets.new(@delivery, [:named_table, :ordered_set, :public, write_concurrency: true])
    :ets.new(@stats, [:named_table, :set, :public, write_concurrency: true])

    interval =
      Keyword.get(
        opts,
        :interval_ms,
        Application.get_env(:ixway, __MODULE__, [])[:interval_ms] || default_interval()
      )

    schedule(interval)
    {:ok, interval}
  end

  defp default_interval do
    if Keyword.has_key?(Application.get_env(:ixway, __MODULE__, []), :interval_ms),
      do: nil,
      else: 1_000
  end

  @doc "Coalesces a daily count for each enabled destination and queues eligible transient deliveries."
  @spec record(
          policy :: map(),
          feature :: String.t(),
          outcome :: String.t(),
          bucket :: String.t(),
          transport :: map()
        ) :: :ok | :unavailable
  def record(policy, feature, outcome, bucket, transport) do
    day = Date.utc_today()

    for {destination, enabled, generation} <- [
          {"local", policy["analytics.local_enabled"], policy.local_generation},
          {"maintainer", policy["analytics.maintainer_enabled"], policy.maintainer_generation}
        ],
        enabled do
      key = {destination, generation, day, feature, outcome, bucket}

      if reserve(:pending, @limit) do
        :ets.update_counter(@cells, key, {2, 1}, {key, 0})
        count(:accepted)
      else
        count(:dropped)
      end
    end

    if policy["analytics.local_enabled"] and is_binary(policy["analytics.plausible_endpoint"]) do
      queue_delivery(policy, feature, outcome, bucket, transport)
    end

    :ok
  rescue
    _error in ArgumentError -> :unavailable
  end

  defp queue_delivery(policy, feature, outcome, bucket, %{ip: ip, user_agent: agent})
       when is_binary(ip) and is_binary(agent) and byte_size(agent) <= 512 and byte_size(ip) <= 45 do
    if safe_transport?(ip, agent) and reserve(:delivery_pending, @delivery_limit) do
      id = System.unique_integer([:monotonic, :positive])

      event = %{
        name: if(outcome == "view", do: "pageview", else: "Workflow"),
        url: "https://ixway.invalid/" <> feature,
        domain: policy["analytics.plausible_domain"],
        props: %{feature: feature, outcome: outcome, duration_bucket: bucket}
      }

      :ets.insert(@delivery, {id, policy.local_generation, event, ip, agent})
    else
      count(:delivery_dropped)
    end
  end

  defp queue_delivery(_policy, _feature, _outcome, _bucket, _transport), do: :ok

  defp safe_transport?(ip, agent) do
    {_scrubbed, detected} = Redact.redact(agent)

    sensitive =
      Enum.any?(~w(api_key bearer jwt email home_path base64_token)a, &Map.has_key?(detected, &1))

    match?({:ok, _}, :inet.parse_address(String.to_charlist(ip))) and
      not String.contains?(agent, ["\r", "\n"]) and not sensitive
  end

  defp reserve(key, limit) do
    if :ets.update_counter(@stats, key, {2, 1}, {key, 0}) <= limit do
      true
    else
      :ets.update_counter(@stats, key, {2, -1})
      false
    end
  end

  @doc "Adjusts a node-local health counter and returns its new value."
  @spec count(key :: atom(), n :: integer()) :: integer()
  def count(key, n \\ 1) when is_atom(key),
    do: :ets.update_counter(@stats, key, {2, n}, {key, 0})

  @doc "Returns a snapshot of node-local buffer and delivery counters."
  @spec stats() :: %{optional(atom()) => integer()}
  def stats, do: @stats |> :ets.tab2list() |> Map.new()

  @doc "Synchronously flush from the caller, also useful for isolated qualification."
  @spec flush() :: :ok
  def flush do
    policy = Policy.current()

    Enum.each(:ets.tab2list(@cells), fn {key, _snapshot} -> flush_cell(key, policy) end)

    :ok
  end

  defp flush_cell(key, policy) do
    case :ets.take(@cells, key) do
      [{^key, n}] ->
        count(:pending, -n)
        if current?(key, policy), do: persist(key, n), else: count(:stale_dropped, n)

      [] ->
        :ok
    end
  end

  defp current?({"local", generation, _day, _feature, _outcome, _bucket}, policy),
    do: policy["analytics.local_enabled"] and generation == policy.local_generation

  defp current?({"maintainer", generation, _day, _feature, _outcome, _bucket}, policy),
    do: policy["analytics.maintainer_enabled"] and generation == policy.maintainer_generation

  defp persist({destination, generation, day, feature, outcome, bucket}, count) do
    conflict = from r in Rollup, update: [set: [count: fragment("? + EXCLUDED.count", r.count)]]

    Repo.insert_all(
      Rollup,
      [
        %{
          id: Ecto.UUID.generate(),
          destination: destination,
          generation: generation,
          day: day,
          feature: feature,
          outcome: outcome,
          duration_bucket: bucket,
          count: count,
          exported_count: 0
        }
      ],
      conflict_target: [:day, :feature, :outcome, :duration_bucket, :destination, :generation],
      on_conflict: conflict
    )
  end

  @doc "Take one transient Plausible event. It is never retried or written to disk."
  @spec take_delivery() :: {pos_integer(), String.t(), map(), String.t(), String.t()} | nil
  def take_delivery do
    case :ets.first(@delivery) do
      :"$end_of_table" ->
        nil

      id ->
        case :ets.take(@delivery, id) do
          [event] ->
            count(:delivery_pending, -1)
            event

          [] ->
            nil
        end
    end
  end

  @doc false
  @spec reset() :: :ok
  def reset do
    Enum.each(tables(), &:ets.delete_all_objects/1)
    :ok
  end

  @impl true
  def handle_info(:flush, interval) do
    # The telemetry plane is deliberately lossy on database unavailability.
    # Classify the failure without retaining exception messages or payloads.
    try do
      if :ets.info(@cells, :size) > 0, do: flush()
    rescue
      _error in [Postgrex.Error, DBConnection.ConnectionError] -> count(:storage_failed)
    end

    schedule(interval)
    {:noreply, interval}
  end

  defp schedule(nil), do: :ok
  defp schedule(interval), do: Process.send_after(self(), :flush, interval)
end
