defmodule Ixway.Gateway.SpeedEstimate do
  @moduledoc """
  One speed estimate per backend and model, from three layers of evidence,
  each labelled with where it came from. Reads are ETS and settings-cache
  lookups only; no ledger query runs here.

    * **Fresh** is the fifteen-minute rolling window
      (`Ixway.Gateway.RollingLatency`), counted only while it passes that
      window's freshness gate.
    * **Baseline** is the recency-weighted long-run speed from the hour
      buckets (`Ixway.Latency.Baseline`), published here every few minutes.
      It survives quiet periods: a model last used months ago keeps its
      baseline, with its age reported.
    * **Declared** is the operator's Model specs row
      (`routing.profiles`), used only when nothing was measured.

  Fresh and baseline blend as `(n · fresh + k · baseline) / (n + k)`, where
  `n` counts fresh samples and `k` is the baseline's recency-weighted sample
  count, capped at 20. A handful of fresh samples therefore nudges a
  well-evidenced baseline, a sustained change overrides it, and a stale
  baseline (whose weighted count has decayed) yields to fresh evidence
  quickly. The fresh window overlaps the newest bucket, so the most recent
  samples count on both sides; at most fifteen minutes is weighted twice.

  Each metric is resolved separately and carries its own source:
  `:measured` (fresh alone), `:blended`, `:baseline`, `:declared`, or `nil`
  when nothing is known. Unknown is never zero.

  Output rate and first-byte time come from streaming requests; a
  non-streaming request has no output rate. Response time comes from
  non-streaming requests.
  """

  alias Ixway.Gateway.RollingLatency
  alias Ixway.Operator.Settings

  @table __MODULE__
  @prior_cap 20.0
  @min_samples 5

  @typedoc "One metric's resolved value and its provenance."
  @type metric :: %{
          value: float() | nil,
          source: :measured | :blended | :baseline | :declared | nil,
          fresh_samples: non_neg_integer(),
          baseline_samples: non_neg_integer(),
          baseline_weight: float(),
          newest_at: integer() | nil
        }

  @type t :: %{ttft_ms: metric(), output_tps: metric(), duration_ms: metric()}

  @doc "Creates the local table of model speed estimates."
  @spec init_table() :: atom()
  def init_table, do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

  @doc """
  Replaces the published baselines. Each value is keyed `{backend, model}`
  and holds one entry per metric: `%{value, samples, weight, newest_at}`.
  """
  @spec publish(baselines :: map()) :: :ok
  def publish(baselines) do
    :ets.insert(@table, Map.to_list(baselines))

    for {key, _} <- :ets.tab2list(@table),
        not Map.has_key?(baselines, key),
        do: :ets.delete(@table, key)

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "The published baseline for one backend and model, or `nil`."
  @spec baseline(backend :: String.t(), model :: String.t()) :: map() | nil
  def baseline(backend, model) do
    case :ets.lookup(@table, {backend, model}) do
      [{_, baseline}] -> baseline
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  The estimate for one backend and model. `declared` is the Model specs map
  (`routing.profiles`); it is read from settings when not given.
  `now` (unix seconds) is for tests.
  """
  @spec lookup(String.t(), String.t(), map() | nil, integer()) :: t()
  def lookup(backend, model, declared \\ nil, now \\ System.system_time(:second)) do
    declared = Map.get(declared || declared_profiles(), backend <> "/" <> model, %{})
    baseline = baseline(backend, model) || %{}
    stream = fresh(backend, model, true, now)
    unary = fresh(backend, model, false, now)

    %{
      ttft_ms:
        resolve(
          field(stream, :ttft_ms),
          field(stream, :samples),
          baseline[:ttft_ms],
          declared["ttft_ms"]
        ),
      output_tps:
        resolve(
          field(stream, :output_tps),
          field(stream, :throughput_samples),
          baseline[:output_tps],
          declared["output_tps"]
        ),
      duration_ms:
        resolve(field(unary, :duration_ms), field(unary, :samples), baseline[:duration_ms], nil)
    }
  end

  defp field(nil, _key), do: nil
  defp field(stats, key), do: Map.get(stats, key)

  defp fresh(backend, model, stream, now) do
    case RollingLatency.lookup(backend, model, stream, now) do
      {:ok, stats} -> stats
      :unknown -> nil
    end
  end

  defp declared_profiles do
    case Settings.value!("routing.profiles") do
      %{} = profiles -> profiles
      _other -> %{}
    end
  end

  @doc false
  @spec resolve(number() | nil, integer() | nil, map() | nil, number() | nil) :: metric()
  def resolve(fresh, fresh_samples, baseline, declared) do
    fresh_n = if is_number(fresh) and is_integer(fresh_samples), do: fresh_samples, else: 0
    base = usable_baseline(baseline)

    cond do
      base && fresh_n > 0 ->
        k = min(base.weight, @prior_cap)
        value = (fresh_n * fresh + k * base.value) / (fresh_n + k)
        metric(value, :blended, fresh_n, base)

      base ->
        metric(base.value / 1, :baseline, 0, base)

      fresh_n >= @min_samples ->
        metric(fresh / 1, :measured, fresh_n, nil)

      is_number(declared) ->
        metric(declared / 1, :declared, 0, nil)

      true ->
        metric(nil, nil, 0, nil)
    end
  end

  defp usable_baseline(%{value: value, samples: samples} = base)
       when is_number(value) and is_integer(samples) and samples >= @min_samples,
       do: base

  defp usable_baseline(_baseline), do: nil

  defp metric(value, source, fresh_n, base) do
    %{
      value: value,
      source: source,
      fresh_samples: fresh_n,
      baseline_samples: (base && base.samples) || 0,
      baseline_weight: (base && base.weight) || 0.0,
      newest_at: base && base.newest_at
    }
  end
end
