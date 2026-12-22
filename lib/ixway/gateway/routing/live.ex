defmodule Ixway.Gateway.Routing.Live do
  @moduledoc """
  Ranks eligible targets using measured speed and current catalog cost.

  Four objectives:

    * `latency` ranks by the rolling window's first-token time (streamed) or
      duration (not streamed). Every candidate needs fresh measurements.
    * `cost` ranks by cost estimated from request token bounds, never called
      actual spend, and also needs fresh measurements.
    * `throughput` ranks by output rate, fastest first.
    * `completion` ranks by estimated completion time: first-byte time plus
      the expected output at the output rate.

  The two speed objectives read `Ixway.Gateway.SpeedEstimate`, so a model
  with no recent traffic still ranks on its recency-weighted history, or on
  its declared Model specs when it was never measured. A candidate with no
  value from any of them makes the strategy decline to declared order:
  ranking the known ones ahead would favour whatever happened to be used
  before. Output rate and first-byte time come from streaming traffic and
  apply to every request mode.

  The expected output for `completion` is the request's output cap, at most
  4,096 tokens, or 1,024 when it sets none: a cap is a ceiling, not a
  forecast, and an uncapped request is usually a short turn.

  The recorded scalar facts are sufficient for offline replay. Hard
  constraints stay Router-owned and model quality is operator-declared,
  never inferred here.
  """
  @behaviour Ixway.Gateway.Routing.Strategy
  alias Ixway.Gateway.{RollingLatency, SpeedEstimate}

  @objectives ["latency", "cost", "throughput", "completion"]
  @speed_objectives ["throughput", "completion"]
  @default_output_tokens 1_024
  @max_expected_output_tokens 4_096

  @impl true
  def options do
    [
      %{
        key: :objective,
        label: "Rank by",
        type:
          {:enum,
           [
             {"First-token latency", "latency"},
             {"Estimated cost", "cost"},
             {"Output speed", "throughput"},
             {"Estimated completion time", "completion"}
           ]},
        default: "latency"
      }
    ]
  end

  @impl true
  def validate_opts(opts) do
    if Keyword.keys(opts) -- [:objective] == [] and
         Keyword.get(opts, :objective, "latency") in @objectives,
       do: :ok,
       else: {:error, "live objective must be latency, cost, throughput or completion"}
  end

  @doc "The objectives that rank on `Ixway.Gateway.SpeedEstimate` rather than the rolling window."
  @spec speed_objectives() :: [String.t()]
  def speed_objectives, do: @speed_objectives

  @doc "The output tokens `completion` assumes for a request with this output cap."
  @spec expected_output_tokens(max_output_tokens :: term()) :: pos_integer()
  def expected_output_tokens(cap) when is_integer(cap) and cap > 0,
    do: min(cap, @max_expected_output_tokens)

  def expected_output_tokens(_cap), do: @default_output_tokens

  @impl true
  def rank(context, candidates, opts) do
    objective = Keyword.get(opts, :objective, "latency")
    prices = if objective == "cost", do: context.prices.(), else: %{}
    facts = Enum.map(candidates, &fact(objective, &1, prices, context.request))
    rank_facts(facts, candidates, objective, context.constraints[:slo_ms])
  end

  @impl true
  def replay(recorded, context, candidates, opts) do
    rank_facts(
      get_in(recorded, ["feature_values", "facts"]) || [],
      candidates,
      Keyword.get(opts, :objective, "latency"),
      context.constraints[:slo_ms]
    )
  end

  defp fact(objective, target, _prices, request) when objective in @speed_objectives do
    speed = SpeedEstimate.lookup(target.backend, target.model)
    ttft = speed.ttft_ms.value
    tps = speed.output_tps.value
    output = expected_output_tokens(Map.get(request, :max_output_tokens))

    %{
      "target" => %{"backend" => target.backend, "model" => target.model},
      "ttft_ms" => ttft,
      "ttft_source" => source(speed.ttft_ms),
      "output_tps" => tps,
      "output_tps_source" => source(speed.output_tps),
      "fresh_samples" => speed.output_tps.fresh_samples,
      "baseline_samples" => speed.output_tps.baseline_samples,
      "newest_at" => speed.output_tps.newest_at,
      "expected_output_tokens" => output,
      "completion_ms" => completion_ms(ttft, tps, output)
    }
  end

  defp fact(_objective, target, prices, request) do
    stream = Map.get(request, :stream, false)

    case RollingLatency.lookup(target.backend, target.model, stream) do
      {:ok, stats} ->
        %{
          "target" => %{"backend" => target.backend, "model" => target.model},
          "latency_ms" => if(stream, do: stats.ttft_ms, else: stats.duration_ms),
          "ttft_ms" => stats.ttft_ms,
          "duration_ms" => stats.duration_ms,
          "samples" => stats.samples,
          "excluded" => stats.excluded,
          "last_sample_at" => stats.last_sample_at,
          "window_seconds" => stats.window_seconds,
          "estimated_cost_usd" => target_cost(target, prices[target], request)
        }

      :unknown ->
        nil
    end
  end

  defp source(%{source: nil}), do: nil
  defp source(%{source: source}), do: Atom.to_string(source)

  defp completion_ms(ttft, tps, output) when is_number(ttft) and is_number(tps) and tps > 0,
    do: ttft + output / tps * 1_000

  defp completion_ms(_ttft, _tps, _output), do: nil

  defp target_cost(target, price, request) do
    case Ixway.Gateway.Registry.backend(target.backend) do
      {:ok, %{subscription: config}} when is_map(config) -> nil
      {:ok, %{codex_account_id: id}} when is_binary(id) -> nil
      _ -> cost(price, request)
    end
  end

  defp cost(nil, _request), do: nil

  defp cost(price, request) do
    input = Map.get(request, :input_tokens, 0)

    output =
      case Map.get(request, :max_output_tokens, 0) do
        0 -> 65_536
        value -> value
      end

    (input * Decimal.to_float(price.input_per_mtok) +
       output * Decimal.to_float(price.output_per_mtok)) / 1_000_000
  end

  defp rank_facts(facts, candidates, objective, slo) do
    if length(facts) == length(candidates) and Enum.all?(facts, &complete?(&1, objective)) do
      by_key = Map.new(candidates, &{{&1.backend, &1.model}, &1})

      scores =
        Enum.sort_by(facts, fn fact ->
          {is_integer(slo) and is_number(fact["ttft_ms"]) and fact["ttft_ms"] > slo,
           sort_value(fact, objective)}
        end)

      ranked = Enum.map(scores, &by_key[{&1["target"]["backend"], &1["target"]["model"]}])

      if Enum.any?(ranked, &is_nil/1),
        do: :fallback,
        else:
          {:ranked, ranked,
           %{
             strategy: "live",
             version: 1,
             feature_values: %{facts: facts},
             scores: scores,
             verdict: objective,
             fallback: nil
           }}
    else
      :fallback
    end
  end

  # Fastest output first: the negated rate sorts ascending like the rest.
  defp sort_value(fact, "throughput"), do: -fact["output_tps"]
  defp sort_value(fact, "completion"), do: fact["completion_ms"]
  defp sort_value(fact, "cost"), do: fact["estimated_cost_usd"]
  defp sort_value(fact, _latency), do: fact["latency_ms"]

  defp complete?(nil, _objective), do: false

  defp complete?(fact, "throughput"),
    do: is_number(fact["output_tps"]) and fact["output_tps"] > 0

  defp complete?(fact, "completion"), do: is_number(fact["completion_ms"])

  defp complete?(fact, objective),
    do:
      is_number(fact["latency_ms"]) and
        (objective != "cost" or is_number(fact["estimated_cost_usd"]))
end
