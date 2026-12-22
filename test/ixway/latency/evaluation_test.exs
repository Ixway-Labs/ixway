defmodule Ixway.Latency.EvaluationTest do
  @moduledoc """
  The shipping gate is measured on a bucket-stratified holdout. A learned
  model that does not beat the recorded analytic estimate is rejected; the
  router never sees it.
  """

  use ExUnit.Case, async: true

  alias Ixway.Latency.Evaluation

  test "accepts only when held-out MAPE beats the analytic estimator" do
    samples = samples(fn actual -> actual * 1.5 end)

    assert {:ok, result} = Evaluation.run(samples, min_train: 20, min_test: 5)
    assert result.accepted?
    assert result.learned_mape < result.analytic_mape
    assert result.train_samples >= 20
    assert result.test_samples >= 5
  end

  test "rejects a learned model that cannot beat the analytic baseline" do
    samples = samples(& &1)

    assert {:ok, result} = Evaluation.run(samples, min_train: 20, min_test: 5)
    refute result.accepted?
    assert result.learned_mape >= result.analytic_mape
  end

  test "refuses a corpus too small to support a held-out claim" do
    assert {:error, {:corpus_too_small, _train, _test}} =
             Evaluation.run(Enum.take(samples(& &1), 8), min_train: 20, min_test: 5)
  end

  defp samples(analytic) do
    for index <- 1..100 do
      input = 100 + rem(index * 977, 12_000)
      queue = rem(index, 5)
      actual = 50 + input * 0.08 + queue * queue * 130

      %{
        id: Integer.to_string(index),
        requested_at: DateTime.add(~U[2026-01-01 00:00:00Z], index, :minute),
        features: %{
          input_tokens: input,
          queue_depth: queue,
          running_requests: min(queue, 2),
          kv_usage: nil,
          prefix_cache_match: nil,
          in_flight_input_tokens: input * queue
        },
        actual_ms: actual,
        analytic_ms: analytic.(actual)
      }
    end
  end
end
