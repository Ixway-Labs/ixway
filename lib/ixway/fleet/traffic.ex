defmodule Ixway.Fleet.Traffic do
  @moduledoc """
  Bounded, recent settlement statistics for the fleet traffic map.

  One subscriber per node folds the existing raw settlement topic, which already
  crosses the cluster. Subscribing to the cluster-broadcast TailDigest instead
  would count each peer's copy. Nothing is added to dispatch or settlement.
  Sixty one-second buckets hold scalar totals, never requests, bodies or keys.
  At most 512 backend identities are retained; overflow is disclosed. Retired
  identities expire with the window. These are observations received since this
  collector started, not a durable ledger or provider-side queue telemetry.

  Readers poll at most once per second. The one-second sweep also drains idle
  windows. Latencies are arithmetic means over non-nil samples; token and cost
  coverage travel beside their known subtotals; the `CostParts` counters are
  the parts of the cost no price declared (`Ixway.Observe.CostParts`),
  carried so the page can label them. Rejected requests without a
  backend belong to no destination and are excluded.
  """
  use GenServer

  alias Ixway.Observe.CostParts

  @window 60
  @max_backends 512

  @doc "Starts the collector for the fleet map’s recent settlement window."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc "Reads recent traffic statistics with a bounded wait for the collector."
  @spec snapshot(server :: GenServer.server()) :: {:ok, map()} | {:error, :unavailable}
  def snapshot(server \\ __MODULE__) do
    GenServer.call(server, :snapshot, 500)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc false
  @spec new(now :: integer()) :: map()
  def new(now), do: %{since: now, buckets: %{}, omitted: 0}

  @doc false
  @spec record(state :: map(), row :: map(), now :: integer()) :: map()
  def record(state, %{backend_id: backend} = row, now) when is_binary(backend) do
    if Map.has_key?(state.buckets, backend) or map_size(state.buckets) < @max_backends do
      buckets = Map.get(state.buckets, backend, %{})
      buckets = fresh_buckets(buckets, now)
      bucket = add(Map.get(buckets, now, empty()), sample(row))
      %{state | buckets: Map.put(state.buckets, backend, Map.put(buckets, now, bucket))}
    else
      %{state | omitted: state.omitted + 1}
    end
  end

  def record(state, _row, _now), do: state

  @doc false
  @spec prune(state :: map(), now :: integer()) :: map()
  def prune(state, now) do
    buckets =
      for {backend, buckets} <- state.buckets,
          fresh = Map.filter(buckets, fn {at, _} -> at > now - @window end),
          map_size(fresh) > 0,
          into: %{},
          do: {backend, fresh}

    %{state | buckets: buckets}
  end

  @doc false
  @spec project(state :: map(), now :: integer()) :: map()
  def project(state, now) do
    state = prune(state, now)

    backends =
      Map.new(state.buckets, fn {backend, buckets} ->
        total = Enum.reduce(Map.values(buckets), empty(), &add/2)

        {backend,
         Map.merge(total, %{
           ttft_ms: mean(total.ttft_sum, total.ttft_samples),
           duration_ms: mean(total.duration_sum, total.duration_samples),
           series: for(at <- (now - 59)..now, do: Map.get(buckets, at, %{count: 0}).count),
           error_series: for(at <- (now - 59)..now, do: error_rate(Map.get(buckets, at))),
           recent: Enum.any?(buckets, fn {at, _} -> at >= now - 2 end)
         })}
      end)

    %{
      backends: backends,
      seconds: min(@window, max(1, now - state.since)),
      omitted: state.omitted
    }
  end

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(Ixway.PubSub, Ixway.Observe.tail_topic())
    Process.send_after(self(), :sweep, 1_000)
    {:ok, new(now())}
  end

  @impl true
  def handle_call(:snapshot, _from, state), do: {:reply, {:ok, project(state, now())}, state}

  @impl true
  def handle_info({:gateway_request, row}, state), do: {:noreply, record(state, row, now())}

  def handle_info(:sweep, state) do
    Process.send_after(self(), :sweep, 1_000)
    {:noreply, prune(state, now())}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp fresh_buckets(buckets, now) do
    if Map.has_key?(buckets, now),
      do: buckets,
      else: Map.filter(buckets, fn {at, _} -> at > now - @window end)
  end

  # Errors over settlements for one second; a second with no settlements has
  # no rate (nil), not a rate of zero.
  defp error_rate(%{count: count, errors: errors}) when count > 0, do: errors / count
  defp error_rate(_bucket), do: nil

  defp now, do: System.monotonic_time(:second)
  defp mean(_sum, 0), do: nil
  defp mean(sum, samples), do: sum / samples

  defp empty do
    %{
      count: 0,
      errors: 0,
      output_tokens: 0,
      usage_missing: 0,
      cost: Decimal.new(0),
      unpriced: 0,
      estimated_rows: 0,
      estimated_cost_usd: Decimal.new(0),
      policy_zero_rows: 0,
      ttft_sum: 0,
      ttft_samples: 0,
      duration_sum: 0,
      duration_samples: 0
    }
  end

  defp sample(row) do
    priced = row[:unpriced] == false and not is_nil(row[:cost_usd])

    %{
      count: 1,
      errors: error_count(row),
      output_tokens: row[:output_tokens] || 0,
      usage_missing: if(is_nil(row[:output_tokens]), do: 1, else: 0),
      cost: if(priced, do: Decimal.new(row.cost_usd), else: Decimal.new(0)),
      unpriced: if(priced, do: 0, else: 1),
      ttft_sum: row[:ttft_ms] || 0,
      ttft_samples: measured(row[:ttft_ms]),
      duration_sum: row[:duration_ms] || 0,
      duration_samples: measured(row[:duration_ms])
    }
    |> Map.merge(CostParts.fold([row]))
  end

  defp measured(value) when is_number(value), do: 1
  defp measured(_), do: 0
  defp error_count(%{interrupted: true}), do: 1
  defp error_count(%{status: status}) when status not in [nil, "ok", :ok], do: 1
  defp error_count(%{http_status: status}) when is_integer(status) and status >= 400, do: 1
  defp error_count(_), do: 0

  defp add(left, right) do
    Map.merge(left, right, fn
      key, a, b when key in [:cost, :estimated_cost_usd] -> Decimal.add(a, b)
      _key, a, b -> a + b
    end)
  end
end
