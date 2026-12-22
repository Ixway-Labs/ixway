defmodule Ixway.Latency.GradientBoostedStumps do
  @moduledoc """
  A small gradient-boosted regression tree model for latency prediction.

  The obvious choice is an XGBoost-style model on the llm-d feature
  set. Pulling a second native ML runtime into the gateway for six scalar
  features would be disproportionate, so this implements the part of that
  family the problem needs: squared-error gradient boosting over decision
  stumps. Training is off the request path; inference is a bounded walk over
  a JSON-safe list copied into ETS.

  Missing engine signals are first-class. Every stump learns a separate leaf
  for missing values, so the model can train today on open-loop signals and
  consume KV/cache metrics later without treating "unknown" as zero.
  """

  @algorithm "ixway.gbdt-stumps.v1"
  @features ~w(kv_usage input_tokens queue_depth running_requests prefix_cache_match in_flight_input_tokens)

  @type sample :: %{required(:features) => map(), required(:target_ms) => number()}
  @type model :: map()

  @doc "The stable feature order shared by training, persistence, and routing."
  @spec features() :: [String.t()]
  def features, do: @features

  @doc "Fits a deterministic boosted-stump regressor."
  @spec fit(samples :: [sample()], opts :: keyword()) :: model()
  def fit(samples, opts \\ []) when is_list(samples) and samples != [] do
    estimators = Keyword.get(opts, :estimators, 40)
    learning_rate = Keyword.get(opts, :learning_rate, 0.15) / 1
    targets = Enum.map(samples, &(Map.fetch!(&1, :target_ms) / 1))
    base = mean(targets)
    predictions = List.duplicate(base, length(samples))

    {stumps, _predictions} =
      Enum.reduce_while(1..estimators, {[], predictions}, fn _iteration, state ->
        boost(state, samples, targets, learning_rate)
      end)

    %{
      "algorithm" => @algorithm,
      "base_ms" => base,
      "features" => @features,
      "stumps" => Enum.reverse(stumps)
    }
  end

  @doc "Predicts milliseconds from a persisted model and a partial feature map."
  @spec predict(model :: model(), features :: map()) :: {:ok, float()} | {:error, term()}
  def predict(
        %{"algorithm" => @algorithm, "base_ms" => base, "stumps" => stumps},
        features
      )
      when is_number(base) and is_list(stumps) and is_map(features) do
    prediction =
      Enum.reduce(stumps, base / 1, fn stump, total ->
        total + stump_value(stump, value(features, stump["feature"]))
      end)

    if finite?(prediction), do: {:ok, max(prediction, 0.0)}, else: {:error, :non_finite}
  rescue
    _invalid_model -> {:error, :invalid_model}
  end

  def predict(_model, _features), do: {:error, :invalid_model}

  defp boost({stumps, predicted}, samples, targets, learning_rate) do
    residuals = Enum.zip_with(targets, predicted, &(&1 - &2))

    case best_stump(samples, residuals, learning_rate) do
      nil ->
        {:halt, {stumps, predicted}}

      stump ->
        next =
          Enum.zip_with(samples, predicted, fn sample, current ->
            current + stump_value(stump, value(sample.features, stump["feature"]))
          end)

        {:cont, {[stump | stumps], next}}
    end
  end

  defp best_stump(samples, residuals, learning_rate) do
    @features
    |> Enum.flat_map(&feature_stumps(samples, residuals, &1, learning_rate))
    |> Enum.min_by(& &1.error, fn -> nil end)
    |> case do
      nil -> nil
      candidate -> Map.delete(candidate, :error)
    end
  end

  defp feature_stumps(samples, residuals, feature, learning_rate) do
    observed =
      samples
      |> Enum.map(&value(&1.features, feature))
      |> Enum.filter(&is_number/1)
      |> Enum.map(&(&1 / 1))
      |> Enum.uniq()
      |> Enum.sort()

    for threshold <- thresholds(observed) do
      groups =
        samples
        |> Enum.zip(residuals)
        |> Enum.group_by(&branch(&1, feature, threshold))

      left = leaf(groups[:left], learning_rate)
      right = leaf(groups[:right], learning_rate)
      missing = leaf(groups[:missing], learning_rate)

      %{
        "feature" => feature,
        "threshold" => threshold,
        "left" => left,
        "right" => right,
        "missing" => missing,
        error: error(groups, left, right, missing, learning_rate)
      }
    end
  end

  defp branch({sample, _residual}, feature, threshold) do
    case value(sample.features, feature) do
      nil -> :missing
      number when number <= threshold -> :left
      _number -> :right
    end
  end

  # At most 24 candidate thresholds per feature keeps fitting bounded on a
  # sliding window while retaining rare regimes at both ends of the range.
  defp thresholds([]), do: []
  defp thresholds([_value]), do: []

  defp thresholds(values) do
    pairs = Enum.zip(values, tl(values))
    pair_count = length(pairs)

    if pair_count <= 24 do
      Enum.map(pairs, fn {left, right} -> (left + right) / 2 end)
    else
      pairs = List.to_tuple(pairs)
      last = pair_count - 1

      0..23
      |> Enum.map(&elem(pairs, round(&1 * last / 23)))
      |> Enum.uniq()
      |> Enum.map(fn {left, right} -> (left + right) / 2 end)
    end
  end

  defp leaf(nil, _learning_rate), do: 0.0
  defp leaf([], _learning_rate), do: 0.0

  defp leaf(rows, learning_rate) do
    rows
    |> Enum.map(fn {_sample, residual} -> residual end)
    |> mean()
    |> Kernel.*(learning_rate)
  end

  defp error(groups, left, right, missing, learning_rate) do
    [left: left, right: right, missing: missing]
    |> Enum.reduce(0.0, fn {group, learned_leaf}, total ->
      # Undo the learning-rate scale while scoring the split. The split is
      # selected on the residual it can explain; shrinkage is applied only
      # when the stump joins the ensemble.
      fitted = if learning_rate == 0, do: 0.0, else: learned_leaf / learning_rate

      Enum.reduce(groups[group] || [], total, fn {_sample, residual}, sum ->
        delta = residual - fitted
        sum + delta * delta
      end)
    end)
  end

  defp stump_value(stump, nil), do: number!(stump["missing"])

  defp stump_value(stump, value) when is_number(value) do
    if value <= number!(stump["threshold"]),
      do: number!(stump["left"]),
      else: number!(stump["right"])
  end

  defp value(features, feature) do
    case Map.fetch(features, feature) do
      {:ok, value} -> value
      :error -> Map.get(features, String.to_existing_atom(feature))
    end
  end

  defp number!(number) when is_number(number), do: number / 1

  defp mean(values), do: Enum.sum(values) / length(values)

  defp finite?(number), do: is_number(number) and abs(number) < 1.0e308
end
