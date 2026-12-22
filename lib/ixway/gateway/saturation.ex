defmodule Ixway.Gateway.Saturation do
  @moduledoc """
  The diversion control loop (docs/local-inference-fleet.md) — deciding, per request,
  whether a backend is too busy to send this one to.

  Terminology is deliberate and load-bearing: **diversion**, never spillover or
  burst. Those words already mean *provision more GPUs* in this market (Azure
  PTU overflow, SkyPilot, Slurm bursting), and the contrast is the point:
  bursting provisions hardware over 3–10 minutes, diversion redirects an
  individual in-flight request in milliseconds.

  ## Why hysteresis, not a bare threshold

  A bare `depth >= limit` test oscillates. On a serialized backend the moment
  one request finishes the depth drops below the line, the next request goes
  local, and it is instantly saturated again — so traffic alternates between
  local and cloud on every single completion. That is worse than either pure
  policy: it pays cloud prices *and* keeps the local queue full, and it makes
  the routing decision unpredictable for anyone reading the trace.

  So diversion latches. A backend enters the diverted state at `max_parallel`
  and leaves it only when it has drained to the low-water mark — one below the
  limit, i.e. genuinely idle for a serialized engine — and only after a
  minimum dwell has elapsed. The dwell is the damping term: it stops a single
  fast completion mid-burst from flipping the decision back before the queue
  has actually recovered.

  ## What "no signal" means here

  `InFlight.depth/1` returns 0 for a backend nobody has dispatched to *and* for
  a backend whose accounting is gone. Those must not be conflated: acting on a
  dead counter would route every request at a saturated node. When the
  accounting is unavailable this module reports "not saturated" — the
  conservative answer, because the alternative is diverting all traffic to the
  cloud on the strength of a signal we do not have.

  A backend with no declared `max_parallel` is never saturated either.
  Inventing a limit would divert traffic off a backend that was coping.

  ## The depth is cluster-true, because the limit is

  `max_parallel` describes the engine's total capacity, not this node's share
  of it: k nodes each latching on their own counters would admit k × the
  limit onto a shared serialized engine before the first diversion. So the
  capacity arm compares the limit against local depth **plus** every peer's
  fresh depth from `Ixway.Gateway.FleetDepth`'s mirror.
  When the mirror is stale or missing it contributes 0 and the check degrades
  to exactly the node-local behavior — failing open to local-only, because a
  ghost remote depth would divert healthy traffic to paid cloud.
  """

  alias Ixway.Gateway.{Backend, FleetDepth, InFlight, LatencyFeatures, LatencyPredictor}
  alias Ixway.Gateway.WaitEstimate

  # How long a backend stays diverted before it may be reconsidered, even if
  # it drained immediately. Short enough to not strand traffic in the cloud,
  # long enough to outlast the completion of a single queued request.
  @dwell_ms 500

  @typedoc "Why a routing decision went the way it did."
  @type verdict ::
          :available
          | {:saturated, depth :: non_neg_integer(), limit :: pos_integer()}
          | {:slo_breach, predicted_ms :: non_neg_integer(), slo_ms :: pos_integer()}

  @doc """
  Whether `backend` currently has capacity for another request.

  Reads and updates the latch, so call it once per candidate per request
  rather than treating it as a pure predicate.
  """
  @spec check(Backend.t(), slo_ms :: pos_integer() | nil) :: verdict()
  def check(backend, slo_ms \\ nil)

  def check(%Backend{} = backend, slo_ms) do
    check(backend, slo_ms, LatencyFeatures.capture(backend.id, nil))
  end

  @doc "As `check/2`, using the request's already-captured latency features."
  @spec check(Backend.t(), pos_integer() | nil, map()) :: verdict()
  def check(%Backend{} = backend, slo_ms, features) when is_map(features) do
    if InFlight.unavailable?() do
      # No signal is not the same as no load. Reporting saturation here would
      # divert everything on the strength of a counter that does not exist.
      :available
    else
      capacity_verdict(backend, slo_ms, features)
    end
  end

  @doc """
  Whether `model` on `backend` is under its own concurrency cap
  (`max_in_flight`, ADR-0272) — `max_parallel`'s rule for one model: the
  same cluster-true depth, the same latch and dwell, keyed by backend and
  model. `{:model_saturated, depth, limit}` when it is at the cap; a model
  with no cap, or no accounting, is `:available`.

  Like `check/2` it advances the latch, so call it once per candidate.
  """
  @spec check_model(Backend.t(), String.t()) ::
          :available | {:model_saturated, non_neg_integer(), pos_integer()}
  def check_model(%Backend{} = backend, model) when is_binary(model) do
    case Backend.model_setting(backend, model) do
      %{max_in_flight: limit} when is_integer(limit) and limit > 0 ->
        if InFlight.unavailable?(), do: :available, else: model_verdict(backend, model, limit)

      _uncapped ->
        :available
    end
  end

  defp model_verdict(backend, model, limit) do
    depth =
      InFlight.model_depth(backend.id, model) + FleetDepth.remote_model_depth(backend.id, model)

    # Not counted in `ixway_gateway_diverted_total`: that series is the
    # backend's capacity, and its diversion report reads it that way.
    case evaluate({backend.id, model}, depth, limit, false) do
      :available -> :available
      {:saturated, depth, limit} -> {:model_saturated, depth, limit}
    end
  end

  defp capacity_verdict(%Backend{max_parallel: limit} = backend, slo_ms, features)
       when is_integer(limit) and limit > 0 do
    depth = InFlight.depth(backend.id) + FleetDepth.remote_depth(backend.id)

    case evaluate(backend.id, depth, limit, true) do
      :available -> slo_verdict(backend, slo_ms, features)
      saturated -> saturated
    end
  end

  defp capacity_verdict(%Backend{} = backend, slo_ms, features),
    do: slo_verdict(backend, slo_ms, features)

  # The SLO arm is what makes diversion a latency decision rather than a
  # capacity one: a backend with a free slot can still be the wrong choice if
  # the queue ahead of it will not clear inside this request's deadline.
  # `:unknown` never diverts — an estimate with no history behind it would
  # look authoritative in the trace while being a guess.
  defp slo_verdict(%Backend{} = backend, slo_ms, features)
       when is_integer(slo_ms) and slo_ms > 0 do
    analytic = WaitEstimate.predict_ms(backend.id)

    case LatencyPredictor.predict_ms(backend.id, features, analytic) do
      {:unknown, _source} -> :available
      {predicted, _source} when predicted > slo_ms -> {:slo_breach, predicted, slo_ms}
      {_within, _source} -> :available
    end
  end

  defp slo_verdict(%Backend{}, _slo_ms, _features), do: :available

  defp evaluate(backend_id, depth, limit, count?) do
    now = System.monotonic_time(:millisecond)

    case dwell_until(backend_id) do
      nil ->
        if depth >= limit do
          latch(backend_id, now, count?)
          {:saturated, depth, limit}
        else
          :available
        end

      until ->
        # Latched. Both conditions must hold to release: the queue has actually
        # drained, *and* the damping window has elapsed. Requiring only the
        # first is what makes a bare threshold oscillate on every completion.
        if depth <= low_water(limit) and now >= until do
          release(backend_id)
          :available
        else
          {:saturated, depth, limit}
        end
    end
  end

  # One below the limit, so a serialized backend must be genuinely idle before
  # traffic returns to it rather than merely one-below-full.
  defp low_water(limit), do: max(limit - 1, 0)

  defp dwell_until(backend_id) do
    case :ets.lookup(InFlight.diverting_table(), backend_id) do
      [{^backend_id, until}] -> until
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp latch(backend_id, now, count?) do
    :ets.insert(InFlight.diverting_table(), {backend_id, now + @dwell_ms})

    if count?,
      do:
        :telemetry.execute([:ixway, :gateway, :diverted], %{count: 1}, %{backend_id: backend_id})

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp release(backend_id) do
    :ets.delete(InFlight.diverting_table(), backend_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Whether `backend_id` is currently latched into the diverted state."
  @spec diverting?(backend_id :: String.t()) :: boolean()
  def diverting?(backend_id), do: dwell_until(backend_id) != nil
end
