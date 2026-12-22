defmodule Ixway.Latency.Evaluation do
  @moduledoc """
  Held-out activation gate for learned latency models.

  Samples are split deterministically inside input-size × queue-depth buckets,
  so rare loaded/large-prompt regimes reach the holdout instead of being
  washed out by idle, short requests. A model is accepted only when its MAPE
  is strictly lower than the analytic estimator recorded with the same rows.
  """

  alias Ixway.Latency.GradientBoostedStumps

  @type sample :: %{
          required(:id) => term(),
          required(:requested_at) => DateTime.t(),
          required(:features) => map(),
          required(:actual_ms) => number(),
          required(:analytic_ms) => number()
        }

  @doc "Fits, evaluates, and returns the model plus the evidence for activation."
  @spec run(samples :: [sample()], opts :: keyword()) :: {:ok, map()} | {:error, term()}
  def run(samples, opts \\ []) when is_list(samples) do
    min_train = Keyword.get(opts, :min_train, 200)
    min_test = Keyword.get(opts, :min_test, 50)
    {train, test} = stratified_split(samples)

    if length(train) < min_train or length(test) < min_test do
      {:error, {:corpus_too_small, length(train), length(test)}}
    else
      training = Enum.map(train, &%{features: &1.features, target_ms: &1.actual_ms})
      model = GradientBoostedStumps.fit(training, opts)

      learned =
        Enum.map(test, fn sample ->
          {:ok, prediction} = GradientBoostedStumps.predict(model, sample.features)
          {sample.actual_ms, prediction}
        end)

      analytic = Enum.map(test, &{&1.actual_ms, &1.analytic_ms})
      learned_mape = mape(learned)
      analytic_mape = mape(analytic)

      {:ok,
       %{
         accepted?: learned_mape < analytic_mape,
         model: model,
         learned_mape: learned_mape,
         analytic_mape: analytic_mape,
         train_samples: length(train),
         test_samples: length(test),
         feature_schema: GradientBoostedStumps.features()
       }}
    end
  end

  @doc "Bucket-stratified, deterministic 80/20 split."
  @spec stratified_split(samples :: [sample()]) :: {[sample()], [sample()]}
  def stratified_split(samples) do
    samples
    |> Enum.group_by(&bucket/1)
    |> Enum.sort_by(fn {bucket, _rows} -> bucket end)
    |> Enum.reduce({[], []}, fn {_bucket, rows}, {train, test} ->
      {bucket_train, bucket_test} =
        rows
        |> Enum.sort_by(&{&1.requested_at, to_string(&1.id)})
        |> Enum.with_index()
        |> Enum.split_with(fn {_sample, index} -> rem(index, 5) != 4 end)

      {train ++ Enum.map(bucket_train, &elem(&1, 0)), test ++ Enum.map(bucket_test, &elem(&1, 0))}
    end)
  end

  defp bucket(sample) do
    input = numeric(sample.features, :input_tokens)
    queue = numeric(sample.features, :queue_depth)

    input_bucket =
      cond do
        input < 1_000 -> 0
        input < 4_000 -> 1
        input < 16_000 -> 2
        true -> 3
      end

    queue_bucket =
      cond do
        queue == 0 -> 0
        queue == 1 -> 1
        queue < 4 -> 2
        true -> 3
      end

    {input_bucket, queue_bucket}
  end

  defp numeric(features, key) do
    value =
      case Map.fetch(features, key) do
        {:ok, found} -> found
        :error -> Map.get(features, Atom.to_string(key))
      end

    case value do
      value when is_number(value) -> value
      _missing -> 0
    end
  end

  defp mape(pairs) do
    pairs
    |> Enum.map(fn {actual, predicted} -> abs(actual - predicted) / max(abs(actual), 1.0) end)
    |> then(&(Enum.sum(&1) / length(&1)))
  end
end
