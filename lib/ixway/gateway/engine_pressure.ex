defmodule Ixway.Gateway.EnginePressure do
  @moduledoc """
  Versioned, damped engine-pressure preference for enforced local-first intents.

  Fresh queue >= 1, KV pressure >= 0.95, or running work at the known engine
  ceiling latches preference for an alternative. Release requires 500 ms dwell
  and observed low water on every triggering signal: queue zero, KV <= 0.85,
  and running work below capacity. Missing or stale observations never initiate
  paid-cloud diversion, even when an older observation latched the endpoint.
  This is a declared heuristic, never a hard admission permit or SLO guarantee.
  """

  alias Ixway.Gateway.{EngineCapacity, InFlight}

  @dwell_ms 500
  @high_kv 0.95
  @low_kv 0.85

  @doc "Updates the pressure latch from fresh engine evidence and reports whether to prefer an alternative."
  @spec check(map(), integer()) :: {:available | :engine_pressure, map()}
  def check(backend, now \\ System.monotonic_time(:millisecond)) do
    case EngineCapacity.lookup(backend) do
      {:ok, snapshot} -> evaluate(backend, snapshot, now)
      {:unknown, reason} -> {:available, %{"version" => 1, "status" => to_string(reason)}}
    end
  end

  defp evaluate(backend, snapshot, now) do
    capacity = snapshot.max_running_requests || Map.get(backend, :max_parallel)
    signals = signals(snapshot, capacity)
    key = {:engine_pressure, backend.id}
    identity = {EngineCapacity.fingerprint(backend), snapshot.source, snapshot.generation}
    state = latch_state(key, identity)
    {verdict, state} = transition(key, identity, state, signals, now)
    {verdict, evidence(snapshot, capacity, state, now)}
  rescue
    ArgumentError -> {:available, %{"version" => 1, "status" => "accounting_unavailable"}}
  end

  defp signals(snapshot, capacity) do
    %{
      "queue" => snapshot.queued_requests,
      "kv" => snapshot.kv_usage,
      "running" => running_fraction(snapshot.running_requests, capacity)
    }
  end

  defp running_fraction(running, capacity)
       when is_number(capacity) and capacity > 0 and is_number(running), do: running / capacity

  defp running_fraction(_running, _capacity), do: nil

  defp transition(key, identity, state, signals, now) do
    high = Enum.filter(Map.keys(signals), &high?(&1, signals[&1]))

    case high do
      [] -> quiet_latch(key, state, signals, now)
      _ -> latch(key, identity, state, high, now)
    end
  end

  defp latch(key, identity, state, high, now) do
    next =
      if state,
        do: %{state | triggers: Enum.uniq(state.triggers ++ high)},
        else: %{until: now + @dwell_ms, triggers: high, identity: identity}

    :ets.insert(InFlight.diverting_table(), {key, next})
    {:engine_pressure, next}
  end

  defp quiet_latch(_key, nil, _signals, _now), do: {:available, nil}

  defp quiet_latch(key, state, signals, now) do
    cond do
      Enum.any?(state.triggers, &is_nil(signals[&1])) ->
        {:available, state}

      low_water?(state, signals, now) ->
        :ets.delete(InFlight.diverting_table(), key)
        {:available, nil}

      true ->
        {:engine_pressure, state}
    end
  end

  defp low_water?(state, signals, now) do
    now >= state.until and Enum.all?(state.triggers, &low?(&1, signals[&1]))
  end

  defp evidence(snapshot, capacity, state, now) do
    %{
      "version" => 1,
      "status" => "fresh",
      "queued_requests" => snapshot.queued_requests,
      "running_requests" => snapshot.running_requests,
      "max_running_requests" => capacity,
      "kv_usage" => snapshot.kv_usage,
      "observed_at" => DateTime.to_iso8601(snapshot.observed_at),
      "source" => to_string(snapshot.source),
      "generation" => inspect(snapshot.generation),
      "sequence" => snapshot.sequence,
      "stale_ms" => snapshot.stale_ms,
      "triggers" => if(state, do: state.triggers, else: []),
      "dwell_remaining_ms" => if(state, do: max(state.until - now, 0), else: 0),
      "thresholds" => %{
        "queue_high" => 1,
        "queue_low" => 0,
        "kv_high" => @high_kv,
        "kv_low" => @low_kv,
        "running_high_fraction" => 1,
        "running_low_fraction" => "below_1",
        "dwell_ms" => @dwell_ms
      }
    }
  end

  defp latch_state(key, identity) do
    case :ets.lookup(InFlight.diverting_table(), key) do
      [{^key, %{identity: ^identity} = state}] -> state
      _ -> nil
    end
  end

  defp high?("queue", value), do: is_number(value) and value >= 1
  defp high?("kv", value), do: is_number(value) and value >= @high_kv
  defp high?("running", value), do: is_number(value) and value >= 1
  defp low?("queue", value), do: is_number(value) and value == 0
  defp low?("kv", value), do: is_number(value) and value <= @low_kv
  defp low?("running", value), do: is_number(value) and value < 1
end
