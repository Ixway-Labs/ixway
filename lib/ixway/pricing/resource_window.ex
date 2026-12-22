defmodule Ixway.Pricing.ResourceWindow do
  @moduledoc """
  Bounded resource occupancy diagnostics from committed upstream intervals.

  One collector per node consumes the existing cluster-wide settlement topic;
  it never rebroadcasts settlements. Request identities deduplicate delivery.
  Successful, failed and interrupted upstream work all contribute when both
  timestamps are known. The union of intervals is counted once, even when
  several backend IDs share one resource. This is gateway-observed occupancy,
  not measured GPU utilization or energy. Queuing and client backpressure can
  be included in an upstream interval.

  Windows cover received settlements since collector start, at most 30 minutes.
  They exclude unfinished upstream work and reset on restart. Missing timestamps,
  clock skew and bounds make allocation unavailable rather than inventing zero.
  The diagnostic does not change old ledger rows or allocate actual energy.
  """
  use GenServer

  alias Ixway.Gateway.Backend
  alias Ixway.Pricing.OnPrem

  @window_ms :timer.minutes(30)
  @max_resources 128
  @max_intervals 2_048
  @prune_ms 1_000

  @doc "Starts the local collector of completed physical resource intervals."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc "Reads occupancy for the backend's shared capacity key, marking unavailable observations incomplete."
  @spec snapshot(Backend.t(), GenServer.server()) :: map()
  def snapshot(backend, server \\ __MODULE__) do
    GenServer.call(server, {:snapshot, Backend.capacity_key(backend)}, 500)
  catch
    :exit, _ -> %{state: :unavailable, complete?: false}
  end

  @doc "Reads all retained resource windows in one bounded dashboard call."
  @spec snapshots(GenServer.server()) :: {:ok, map()} | {:error, :unavailable}
  def snapshots(server \\ __MODULE__) do
    GenServer.call(server, :snapshots, 500)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Clears retained diagnostics and starts a new observation window."
  @spec reset(GenServer.server()) :: :ok
  def reset(server \\ __MODULE__), do: GenServer.call(server, :reset)

  @doc false
  def new(now), do: %{since: now, resources: %{}, omitted_at: nil, pruned_at: now}

  @doc false
  def record(state, row, backend, now) do
    record_key(state, row, backend.id, Backend.capacity_key(backend), now)
  end

  defp record_key(state, row, backend_id, key, now) do
    state = prune_if_due(state, now)

    if Map.has_key?(state.resources, key) or map_size(state.resources) < @max_resources do
      resource = state.resources[key] || %{intervals: %{}, omitted_at: nil}
      id = row[:id]

      cond do
        not is_binary(id) ->
          state

        Map.has_key?(resource.intervals, id) ->
          state

        map_size(resource.intervals) >= @max_intervals ->
          put_in(state, [:resources, key], %{resource | omitted_at: now})

        true ->
          put_in(state, [:resources, key], %{
            resource
            | intervals: Map.put(resource.intervals, id, retained_interval(row, backend_id, now))
          })
      end
    else
      %{state | omitted_at: now}
    end
  end

  defp retained_interval(row, backend_id, now) do
    interval = interval(row, backend_id, now)

    if Map.has_key?(row, :cost_model),
      do: Map.put(interval, :cost_model, OnPrem.declared_facts(row.cost_model)),
      else: interval
  end

  @doc false
  def project(state, key, now) do
    from = max(state.since, now - @window_ms)
    resource = prune_resource(state.resources[key] || %{intervals: %{}, omitted_at: nil}, now)
    intervals = Map.values(resource.intervals)

    valid =
      for %{from: first, to: last, backend: id} <- intervals,
          is_integer(first) and is_integer(last),
          last > from,
          first <= now,
          do: {max(first, from), min(last, now), id}

    durations =
      Enum.reduce(valid, %{}, fn {first, last, id}, acc ->
        Map.update(acc, id, max(last - first, 0), &(&1 + max(last - first, 0)))
      end)

    occupied = union_ms(valid)
    missing = Enum.count(intervals, &is_nil(&1.from))
    omitted = resource.omitted_at || fresh_omission(state.omitted_at, now)
    complete = is_nil(omitted) and missing == 0

    snapshot = %{
      state: window_state(complete, valid),
      complete?: complete,
      source: :gateway_upstream_intervals,
      resource_key: key,
      window_ms: max(now - from, 0),
      occupied_ms: occupied,
      request_ms: Enum.sum(Map.values(durations)),
      by_backend_ms: durations,
      interval_count: length(valid),
      missing_intervals: missing,
      omitted: not is_nil(omitted),
      observed_at: DateTime.from_unix!(now, :millisecond),
      since: DateTime.from_unix!(from, :millisecond)
    }

    immutable = Enum.filter(intervals, &Map.has_key?(&1, :cost_model))

    if immutable == [],
      do: snapshot,
      else:
        Map.put(
          snapshot,
          :immutable_cost_models,
          immutable |> Enum.map(& &1.cost_model) |> Enum.uniq()
        )
  end

  defp window_state(false, _intervals), do: :incomplete
  defp window_state(true, []), do: :unknown
  defp window_state(true, _intervals), do: :observed

  @doc false
  def record_usage(state, row, now) do
    case usage_fields(field(row, :local_resource_usage)) do
      %{version: 1, complete: complete, intervals: intervals}
      when is_boolean(complete) and is_list(intervals) and length(intervals) <= 16 ->
        state = if complete, do: state, else: %{state | omitted_at: now}

        intervals
        |> Enum.with_index()
        |> Enum.reduce(state, fn {usage, index}, state ->
          record_usage_interval(state, field(row, :id), interval_fields(usage), index, now)
        end)

      _ ->
        # Old publishers supply only the final backend, and current registry
        # lookup can re-file their work after a resource edit. Such a message
        # cannot vouch for complete physical allocation or earlier attempts.
        %{state | omitted_at: now}
    end
  end

  defp record_usage_interval(
         state,
         request_id,
         %{backend_id: backend_id, resource_key: key} = usage,
         index,
         now
       ) do
    if bounded_id?(request_id) and bounded_id?(backend_id) and bounded_id?(key) do
      row = %{
        id: request_id <> ":" <> Integer.to_string(index),
        upstream_started_at: parse_time(usage.upstream_started_at),
        completed_at: parse_time(usage.completed_at),
        cost_model: usage.cost_model
      }

      record_key(state, row, backend_id, key, now)
    else
      %{state | omitted_at: now}
    end
  end

  defp record_usage_interval(state, _id, _usage, _index, now),
    do: %{state | omitted_at: now}

  defp usage_fields(value) when is_map(value),
    do: Map.new([:version, :complete, :intervals], &{&1, field(value, &1)})

  defp usage_fields(_invalid), do: nil

  defp interval_fields(value) when is_map(value),
    do:
      Map.new(
        [:backend_id, :resource_key, :upstream_started_at, :completed_at, :cost_model],
        &{&1, field(value, &1)}
      )

  defp interval_fields(_invalid), do: nil
  defp field(map, key), do: Map.get(map, key, map[Atom.to_string(key)])

  defp bounded_id?(value), do: is_binary(value) and byte_size(value) in 1..512

  defp parse_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _offset} -> time
      _ -> nil
    end
  end

  defp parse_time(_value), do: nil

  defp interval(
         %{upstream_started_at: %DateTime{} = first, completed_at: %DateTime{} = last},
         id,
         now
       ) do
    from = DateTime.to_unix(first, :millisecond)
    to = DateTime.to_unix(last, :millisecond)

    if from <= to and to <= now + 5_000,
      do: %{from: from, to: to, backend: id},
      else: %{from: nil, to: now, backend: id}
  end

  defp interval(_row, id, now), do: %{from: nil, to: now, backend: id}

  defp prune_resource(resource, now) do
    %{
      resource
      | intervals:
          Map.filter(resource.intervals, fn {_id, interval} -> interval.to > now - @window_ms end),
        omitted_at: fresh_omission(resource.omitted_at, now)
    }
  end

  defp fresh_omission(at, now) when is_integer(at) and at > now - @window_ms, do: at
  defp fresh_omission(_, _), do: nil

  # Retention work is proportional to the complete fleet. Amortize it across
  # settlements instead of scanning up to 262,144 retained intervals for
  # every received request. Dashboard projections still expire data at read.
  defp prune_if_due(state, now) do
    if now - Map.get(state, :pruned_at, now - @prune_ms) >= @prune_ms,
      do: state |> prune(now) |> Map.put(:pruned_at, now),
      else: state
  end

  defp prune(state, now) do
    resources =
      for {key, resource} <- state.resources,
          fresh = prune_resource(resource, now),
          map_size(fresh.intervals) > 0 or not is_nil(fresh.omitted_at),
          into: %{},
          do: {key, fresh}

    %{state | resources: resources, omitted_at: fresh_omission(state.omitted_at, now)}
  end

  defp union_ms(intervals) do
    intervals
    |> Enum.map(fn {first, last, _} -> {first, last} end)
    |> Enum.sort()
    |> Enum.reduce({0, nil}, fn
      {first, last}, {total, nil} ->
        {total, {first, last}}

      {first, last}, {total, {left, right}} when first <= right ->
        {total, {left, max(last, right)}}

      {first, last}, {total, {left, right}} ->
        {total + right - left, {first, last}}
    end)
    |> then(fn
      {total, nil} -> total
      {total, {first, last}} -> total + max(last - first, 0)
    end)
  end

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(Ixway.PubSub, Ixway.Observe.tail_topic())
    {:ok, new(now())}
  end

  @impl true
  def handle_call({:snapshot, key}, _from, state), do: {:reply, project(state, key, now()), state}

  def handle_call(:snapshots, _from, state) do
    now = now()
    resources = Map.new(state.resources, fn {key, _} -> {key, project(state, key, now)} end)
    {:reply, {:ok, resources}, state}
  end

  def handle_call(:reset, _from, _state), do: {:reply, :ok, new(now())}

  @impl true
  def handle_info({:gateway_request, row}, state) when is_map(row),
    do: {:noreply, record_usage(state, row, now())}

  def handle_info(_message, state), do: {:noreply, state}
  defp now, do: System.system_time(:millisecond)
end
