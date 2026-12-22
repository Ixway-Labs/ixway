defmodule Ixway.Gateway.WaitEstimate do
  @moduledoc """
  How long a request would probably wait before this backend starts serving it
  (docs/local-inference-fleet.md).

  For a **serialized** backend — Ollama, where `OLLAMA_NUM_PARALLEL` defaults
  to 1 and the second concurrent request blocks entirely — the estimator
  needs no scraped metrics and no measured throughput constant:

      predicted_wait ≈ Σ remaining generation time of in-flight requests

  Remaining time comes from what the gateway already knows: how long each
  in-flight request has been running (lease age), against how long requests on
  this backend typically take (a rolling mean the observation plane feeds).

  ## Why a rolling mean rather than a configured constant

  A cached constant is wrong by 2.5×–36× depending on
  load, because concurrency is emergent rather than an input. The same applies
  to duration: a 12B model on a warm cache and the same model cold differ by
  more than any static number survives. So the mean is learned from settled
  requests and decays, which also means a backend nobody has used yet reports
  `:unknown` instead of a confident guess.

  ## Why `:unknown` is a real answer

  A wait estimate with no data behind it is worse than no estimate: it would
  either divert traffic off a backend that was fine, or hold traffic on one
  that was not, and in both cases the trace would show a number that looked
  authoritative. Callers get `:unknown` and fall back to the binary saturation
  check, which needs no history.

  ## Exact where it matters, bounded everywhere

  The estimate is read per candidate per request, and `Σ max(mean − ageᵢ, 0)`
  cannot come from running sums: the clamp needs every age. So the cost is
  bounded by depth instead of paid in full:

    * **Up to `exact_depth/0` leases** it is computed exactly, from a capped
      range read of the backend's lease ages (`InFlight.elapsed_ms/2`). That is
      where exactness matters: a short serialized queue, where one request's
      error is a whole generation and a burst reading a wrong figure herds onto
      one backend.
    * **Past it** it is read from a summary `Ixway.Gateway.InFlight`'s server
      recomputes on a short tick — `{wait, young, opened, at}`: the exact sum
      at time `at`, how many leases then still had time left, and the arrival
      counter's value — and corrected to now in O(1):

          max(wait − young × age, 0) + arrivals × mean

      Every lease that still had time left has had `age` less of it since
      (a lower bound, off only for the few that finished inside the interval),
      and every arrival since starts with a full mean ahead of it, so a burst
      between ticks raises the estimate at once rather than a tick later. A
      summary older than a second reads `:unknown`, as does a deep backend in
      the one-cast window before its first summary: the server is behind, and
      its last figure — or none — is not a queue to route on.
  """

  alias Ixway.Gateway.InFlight

  @table __MODULE__.Durations
  @summaries __MODULE__.Summaries

  # Exponential decay on the mean. Low enough to track a model swap or a cache
  # going cold within a handful of requests, high enough that one outlier
  # (a 4-token reply, a 2000-token essay) does not swing the estimate.
  @alpha 0.25

  # Below this many samples the mean is not trustworthy enough to route on.
  @min_samples 3

  # Up to this many in-flight leases the estimate is exact per request. The
  # capped read costs ~5µs at 64 (measured beside ~1.5µs at 5), the same order
  # as the rest of one candidate's snapshot; past it the cost grows ~70ns per
  # lease, which is how 1k leases came to cost 0.2ms per read. The backends
  # exactness is for stay far inside it — Ollama defaults to one slot,
  # llama.cpp servers run a handful, and saturation diverts at `max_parallel`
  # — while a backend deeper than 64 is a cloud API or a batching engine,
  # where one more request moves the wait by a sixty-fourth or less and a
  # summary at most one tick old is as good an answer.
  @exact_depth 64

  # Five of InFlight's summary ticks: past this the server is not keeping up.
  @summary_max_age_ms 1_000

  @typedoc "Milliseconds, or `:unknown` when there is no history to estimate from."
  @type estimate :: non_neg_integer() | :unknown

  @doc false
  @spec ensure_table() :: :ok
  def ensure_table do
    # Read per candidate per request (the routing snapshot and the SLO arm),
    # written once per settlement — optimize for both sides.
    new_table(@table)
    # Written by InFlight's server per tick, read per candidate per request.
    new_table(@summaries)
    :ok
  end

  defp new_table(name) do
    :ets.new(name, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])
  rescue
    ArgumentError -> name
  end

  @doc """
  How many leases a backend may hold before its estimate is read from the
  server's summary rather than computed exactly per request.
  """
  @spec exact_depth() :: pos_integer()
  def exact_depth, do: @exact_depth

  @doc false
  @spec summary_max_age_ms() :: pos_integer()
  def summary_max_age_ms, do: @summary_max_age_ms

  @doc false
  @spec summary_table() :: atom()
  def summary_table, do: @summaries

  @doc """
  Folds one settled request's generation duration into the backend's rolling
  mean. Called from the observation plane, never from the request path.
  """
  @spec observe(backend_id :: String.t(), duration_ms :: non_neg_integer()) :: :ok
  def observe(backend_id, duration_ms)
      when is_binary(backend_id) and is_integer(duration_ms) and duration_ms >= 0 do
    case :ets.lookup(@table, backend_id) do
      [{^backend_id, mean, samples}] ->
        blended = @alpha * duration_ms + (1 - @alpha) * mean
        :ets.insert(@table, {backend_id, blended, samples + 1})

      [] ->
        :ets.insert(@table, {backend_id, duration_ms * 1.0, 1})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "The rolling mean generation duration, or `:unknown` without enough samples."
  @spec mean_duration_ms(backend_id :: String.t()) :: estimate()
  def mean_duration_ms(backend_id) when is_binary(backend_id) do
    case :ets.lookup(@table, backend_id) do
      [{^backend_id, mean, samples}] when samples >= @min_samples -> round(mean)
      _other -> :unknown
    end
  rescue
    ArgumentError -> :unknown
  end

  @doc """
  Predicted wait before `backend_id` would start serving a new request.

  Sums the *remaining* time of everything in flight — for each in-flight
  request, how much of the typical duration it has left — which is the
  serialized-backend estimator. An idle backend predicts 0. Exact up to
  `exact_depth/0` leases; past that, the server's summary corrected to now,
  or `:unknown` while there is no fresh summary to read.
  """
  @spec predict_ms(backend_id :: String.t()) :: estimate()
  def predict_ms(backend_id) when is_binary(backend_id) do
    case mean_duration_ms(backend_id) do
      :unknown -> :unknown
      mean -> predict(backend_id, mean, InFlight.depth(backend_id))
    end
  end

  @doc false
  @spec predict_ms(backend_id :: String.t(), elapsed :: (String.t() -> [non_neg_integer()])) ::
          estimate()
  def predict_ms(backend_id, elapsed) when is_binary(backend_id) and is_function(elapsed, 1) do
    case mean_duration_ms(backend_id) do
      :unknown -> :unknown
      mean -> backend_id |> elapsed.() |> remaining(mean) |> elem(0)
    end
  end

  defp predict(_backend_id, _mean, 0), do: 0

  defp predict(backend_id, mean, depth) when depth <= @exact_depth do
    case InFlight.elapsed_ms(backend_id, @exact_depth) do
      {:ok, elapsed} -> elapsed |> remaining(mean) |> elem(0)
      # Grew past the bound between the depth read and this one.
      :more -> summarized(backend_id, mean)
    end
  end

  defp predict(backend_id, mean, _deep), do: summarized(backend_id, mean)

  defp summarized(backend_id, mean) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@summaries, backend_id) do
      [{^backend_id, wait, young, opened_at, at}] when now - at <= @summary_max_age_ms ->
        age = max(now - at, 0)
        arrivals = max(InFlight.opened(backend_id) - opened_at, 0)
        max(wait - young * age, 0) + arrivals * mean

      _missing_or_stale ->
        :unknown
    end
  rescue
    ArgumentError -> :unknown
  end

  # A request already running longer than the mean is assumed nearly done
  # rather than assumed to run forever; clamping at zero keeps one long
  # generation from predicting an unbounded wait for everyone. `young` counts
  # the leases the clamp did not zero, which is what ages a summary.
  defp remaining(elapsed, mean) do
    Enum.reduce(elapsed, {0, 0}, fn
      age, {wait, young} when age < mean -> {wait + mean - age, young + 1}
      _done, acc -> acc
    end)
  end

  @doc """
  Recomputes `backend_id`'s summary exactly: O(its depth).

  Called by `Ixway.Gateway.InFlight`'s server — on the checkout that takes a
  backend past `exact_depth/0`, and on its tick while any backend stays there
  — never from the request path.
  """
  @spec summarize(backend_id :: String.t()) :: :ok
  def summarize(backend_id) when is_binary(backend_id) do
    case mean_duration_ms(backend_id) do
      :unknown ->
        :ets.delete(@summaries, backend_id)

      mean ->
        # The arrival counter is read *before* the walk: a lease that lands
        # mid-walk is then counted twice until the next tick — one mean too
        # pessimistic — rather than missed, which would let a burst herd.
        opened = InFlight.opened(backend_id)
        at = System.monotonic_time(:millisecond)
        {wait, young} = backend_id |> InFlight.elapsed_ms() |> remaining(mean)
        :ets.insert(@summaries, {backend_id, wait, young, opened, at})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  @spec forget_summaries() :: :ok
  def forget_summaries do
    :ets.delete_all_objects(@summaries)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    forget_summaries()
  rescue
    ArgumentError -> :ok
  end
end
