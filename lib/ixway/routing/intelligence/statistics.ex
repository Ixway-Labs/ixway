defmodule Ixway.Routing.Intelligence.Statistics do
  @moduledoc "Descriptive distributions and conservative interval bounds, with explicit sample counts."

  @doc "Summarizes available measurements and reports the sample size."
  @spec distribution([number() | nil]) :: map()
  def distribution(values) do
    values = values |> Enum.filter(&is_number/1) |> Enum.sort()

    %{
      count: length(values),
      p50: quantile(values, 0.5),
      p95: quantile(values, 0.95),
      p99: quantile(values, 0.99)
    }
  end

  @doc "Computes score bounds for an observed success count."
  @spec wilson(non_neg_integer(), non_neg_integer()) :: {float(), float()}
  def wilson(_, 0), do: {0.0, 1.0}

  def wilson(successes, n) do
    p = successes / n
    z2 = 1.96 * 1.96
    center = (p + z2 / (2 * n)) / (1 + z2 / n)
    margin = 1.96 * :math.sqrt(p * (1 - p) / n + z2 / (4 * n * n)) / (1 + z2 / n)
    {max(0.0, center - margin), min(1.0, center + margin)}
  end

  @doc "Estimates success and cost bounds across clusters, leaving them unknown with fewer than two clusters."
  @spec cluster_intervals([map()]) :: map()
  def cluster_intervals(clusters) when length(clusters) < 2,
    do: %{success_lower: nil, success_upper: nil, cost_lower: nil, cost_upper: nil}

  def cluster_intervals(clusters) do
    values = List.to_tuple(clusters)
    n = tuple_size(values)

    {replicates, _} =
      Enum.map_reduce(1..400, :rand.seed_s(:exsss, {123, 456, 789}), fn _, rng ->
        {sample, rng} =
          Enum.reduce(1..n, {%{cost: 0.0, successes: 0, labeled: 0}, rng}, fn _, {acc, state} ->
            {index, state} = :rand.uniform_s(n, state)
            item = elem(values, index - 1)
            {Map.new(acc, fn {key, value} -> {key, value + item[key]} end), state}
          end)

        result = %{
          success: if(sample.labeled > 0, do: sample.successes / sample.labeled),
          cost: if(sample.successes > 0, do: sample.cost / sample.successes)
        }

        {result, rng}
      end)

    success = Enum.map(replicates, & &1.success) |> Enum.filter(&is_number/1) |> Enum.sort()
    cost = Enum.map(replicates, & &1.cost) |> Enum.filter(&is_number/1) |> Enum.sort()
    # Bootstrap cannot express unobserved failures in an all-success sample.
    # Widen its bounds with a Wilson interval at the independent cluster count.
    rate =
      Enum.sum(Enum.map(clusters, & &1.successes)) /
        max(Enum.sum(Enum.map(clusters, & &1.labeled)), 1)

    {wilson_low, wilson_high} = wilson(round(rate * n), n)

    %{
      success_lower: min(quantile(success, 0.025) || 0.0, wilson_low),
      success_upper: max(quantile(success, 0.975) || 1.0, wilson_high),
      cost_lower: if(length(cost) == 400, do: quantile(cost, 0.025)),
      cost_upper: if(length(cost) == 400, do: quantile(cost, 0.975))
    }
  end

  defp quantile([], _), do: nil
  defp quantile(values, q), do: Enum.at(values, max(ceil(length(values) * q) - 1, 0))
end
