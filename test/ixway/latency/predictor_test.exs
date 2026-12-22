defmodule Ixway.Latency.PredictorTest do
  @moduledoc """
  The request-path half of the learned latency predictor: a persisted,
  accepted model is an ETS read; absence, rejection, or a malformed model
  degrades to the analytic estimator rather than changing routing blindly.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.LatencyPredictor
  alias Ixway.Latency.GradientBoostedStumps

  setup do
    LatencyPredictor.reset()
    on_exit(&LatencyPredictor.reset/0)
    :ok
  end

  test "a learned nonlinear model predicts from the llm-d feature schema" do
    samples = nonlinear_samples()
    model = GradientBoostedStumps.fit(samples, estimators: 48, learning_rate: 0.2)

    assert {:ok, prediction} =
             GradientBoostedStumps.predict(model, %{
               input_tokens: 8_000,
               queue_depth: 3,
               running_requests: 2,
               kv_usage: 0.8,
               prefix_cache_match: 0.1,
               in_flight_input_tokens: 20_000
             })

    assert prediction > 1_000
  end

  test "an accepted model is used and every failure falls back to analytic" do
    model = GradientBoostedStumps.fit(nonlinear_samples(), estimators: 24)
    :ok = LatencyPredictor.put("local", model, %{learned_mape: 0.08, analytic_mape: 0.31})

    assert {predicted, :learned} =
             LatencyPredictor.predict_ms("local", %{input_tokens: 8_000, queue_depth: 3}, 9_999)

    assert predicted != 9_999
    assert LatencyPredictor.predict_ms("missing", %{}, 321) == {321, :analytic}

    :ok = LatencyPredictor.put("broken", %{"algorithm" => "unknown"}, %{})
    assert LatencyPredictor.predict_ms("broken", %{}, 654) == {654, :analytic}
  end

  defp nonlinear_samples do
    for input <- [250, 1_000, 4_000, 8_000], queue <- 0..4 do
      features = %{
        input_tokens: input,
        queue_depth: queue,
        running_requests: min(queue, 2),
        kv_usage: queue / 5,
        prefix_cache_match: if(rem(input, 2) == 0, do: 0.1, else: 0.7),
        in_flight_input_tokens: queue * input
      }

      %{features: features, target_ms: 80 + input * 0.12 + queue * queue * 170}
    end
  end
end
