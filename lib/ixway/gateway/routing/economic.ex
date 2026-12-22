defmodule Ixway.Gateway.Routing.Economic do
  @moduledoc """
  Follows a precompiled economic plan inside the normal strategy contract.
  Hard filters remain Router-owned. The plan must cover the current topology;
  absent, expired or incompatible plans decline and reinstate requested floors.
  Runtime work is a finite bucket lookup and a permutation of surviving targets.
  Replay uses the recorded bucket, never today's prices or a rebuilt artifact.
  """
  @behaviour Ixway.Gateway.Routing.Strategy
  alias Ixway.Gateway.Fallback
  alias Ixway.Gateway.Routing.PlanCache

  @impl true
  def options do
    [
      %{
        key: :latency_usd_per_second,
        label: "Value of one second (USD)",
        type: {:number, 0, 1_000},
        default: 0.0
      }
    ]
  end

  @impl true
  def validate_opts(opts) do
    value = Keyword.get(opts, :latency_usd_per_second, 0.0)

    if Keyword.keys(opts) -- [:latency_usd_per_second] == [] and
         is_number(value) and value >= 0 and value <= 1_000,
       do: :ok,
       else: {:error, "economic requires a finite nonnegative latency_usd_per_second"}
  end

  @impl true
  def rank(context, candidates, opts) do
    with {:ok, plan} <- PlanCache.get(context.intent.name),
         true <- same_targets?(plan, Fallback.primary_targets(context.intent)),
         true <- plan["latency_usd_per_second"] == Keyword.get(opts, :latency_usd_per_second, 0.0),
         %{} = bucket <- bucket(plan, context.request) do
      apply_bucket(candidates, bucket, plan["generation"])
    else
      _ -> :fallback
    end
  end

  @impl true
  def replay(recorded, _context, candidates, opts) do
    case recorded do
      %{"feature_values" => %{"bucket" => bucket}, "version" => generation} ->
        if validate_opts(opts) == :ok do
          apply_bucket(candidates, reweight(bucket, opts), generation)
        else
          :fallback
        end

      _ ->
        :fallback
    end
  end

  # Offline sweeps re-score recorded facts, never today's prices or queue depth.
  defp reweight(bucket, opts) do
    weight = Keyword.get(opts, :latency_usd_per_second, 0.0)

    if bucket["latency_usd_per_second"] == weight do
      bucket
    else
      scores =
        bucket["scores"]
        |> Enum.map(&Map.put(&1, "score", &1["cost_usd"] + weight * &1["latency_ms"] / 1_000))
        |> Enum.sort_by(
          &{not Map.get(&1, "account_available", true), &1["slo_breach"], &1["score"],
           &1["target"]["backend"], &1["target"]["model"]}
        )

      Map.merge(bucket, %{"latency_usd_per_second" => weight, "scores" => scores})
    end
  end

  defp same_targets?(plan, targets) do
    expected = Enum.map(targets, &%{"backend" => &1.backend, "model" => &1.model})
    Enum.map(plan["facts"], & &1["target"]) == expected
  end

  defp bucket(plan, request) do
    input = Map.get(request, :input_tokens, 0)

    output =
      case Map.get(request, :max_output_tokens, 0) do
        0 -> 65_536
        value -> value
      end

    priority = if Map.get(request, :priority) == :batch, do: "batch", else: "interactive"

    Enum.find(
      plan["buckets"],
      &(&1["priority"] == priority and input <= &1["input"] and output <= &1["output"])
    )
  end

  defp apply_bucket(candidates, bucket, generation) do
    by_key = Map.new(candidates, &{{&1.backend, &1.model}, &1})

    ranked =
      for %{"target" => target} <- bucket["scores"],
          value = by_key[{target["backend"], target["model"]}],
          value != nil,
          do: value

    if length(ranked) == length(candidates) do
      {:ranked, ranked,
       %{
         strategy: "economic",
         version: generation,
         feature_values: %{bucket: bucket},
         scores: bucket["scores"],
         verdict: :compiled_plan,
         fallback: nil
       }}
    else
      :fallback
    end
  end
end
