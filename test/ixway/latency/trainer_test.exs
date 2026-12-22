defmodule Ixway.Latency.TrainerTest do
  @moduledoc """
  The persistence boundary for learned latency: recorded request snapshots are
  reconstructed into samples, a held-out winner is appended as evidence, and
  only that accepted latest row is copied into request-path ETS.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.LatencyPredictor
  alias Ixway.Latency.{GradientBoostedStumps, ModelEvaluation, Trainer}
  alias Ixway.Observe.RequestRecord

  @backend "trainer-test-backend"
  @from ~U[2026-08-01 00:00:00.000000Z]
  @to ~U[2026-08-02 00:00:00.000000Z]

  setup do
    LatencyPredictor.reset()
    on_exit(&LatencyPredictor.reset/0)
    :ok
  end

  test "trains from recorded snapshots, persists the comparison, and warms ETS" do
    seed_recorded_latency!()

    assert {:ok, evaluation} =
             Trainer.train_backend(@backend,
               window: {@from, @to},
               min_train: 30,
               min_test: 8,
               estimators: 48
             )

    assert evaluation.accepted
    assert evaluation.learned_mape < evaluation.analytic_mape
    assert evaluation.feature_schema == GradientBoostedStumps.features()
    assert Repo.get!(ModelEvaluation, evaluation.id).model["algorithm"] == "ixway.gbdt-stumps.v1"

    assert %{evaluation_id: id} = LatencyPredictor.evidence(@backend)
    assert id == evaluation.id

    LatencyPredictor.reset()
    assert LatencyPredictor.evidence(@backend) == nil
    assert :ok = Trainer.warm()
    assert %{evaluation_id: ^id} = LatencyPredictor.evidence(@backend)
  end

  test "a newer rejected evaluation disables an older accepted model" do
    seed_recorded_latency!()

    assert {:ok, accepted} =
             Trainer.train_backend(@backend,
               window: {@from, @to},
               min_train: 30,
               min_test: 8
             )

    assert accepted.accepted

    rejected =
      Repo.insert!(%ModelEvaluation{
        backend_id: @backend,
        algorithm_version: accepted.algorithm_version,
        feature_schema: accepted.feature_schema,
        model: accepted.model,
        window_start: @from,
        window_end: @to,
        train_samples: accepted.train_samples,
        test_samples: accepted.test_samples,
        analytic_mape: 0.01,
        learned_mape: 0.2,
        accepted: false,
        inserted_at: DateTime.add(accepted.inserted_at, 1, :second)
      })

    assert rejected.inserted_at > accepted.inserted_at
    assert :ok = Trainer.warm()
    assert LatencyPredictor.evidence(@backend) == nil
  end

  test "a learned snapshot is never recycled as its own analytic baseline" do
    seed_recorded_latency!()

    first = Repo.one!(from r in RequestRecord, order_by: r.requested_at, limit: 1)
    [state] = first.routing_decision["candidate_states"]

    Repo.update_all(
      from(r in RequestRecord, where: r.id == ^first.id),
      set: [
        routing_decision: %{
          "candidate_states" => [
            state
            |> Map.put("analytic_wait_ms", nil)
            |> Map.put("predicted_wait_ms", 123)
            |> Map.put("prediction_source", "learned")
          ]
        }
      ]
    )

    samples = Trainer.samples(@backend, @from, @to)

    assert length(samples) == 79
    refute Enum.any?(samples, &(&1.id == first.id))
  end

  defp seed_recorded_latency! do
    rows =
      for index <- 1..80 do
        input = 100 + rem(index * 977, 12_000)
        queue = rem(index, 5)
        actual_ms = round(40 + input * 0.09 + queue * queue * 140)
        requested_at = DateTime.add(@from, index * 10, :second)

        %{
          id: Ecto.UUID.generate(),
          backend_id: @backend,
          requested_at: requested_at,
          first_byte_at: DateTime.add(requested_at, actual_ms, :millisecond),
          status: "ok",
          inflight_at_dispatch: queue,
          total_input_tokens: input,
          usage: %{"input_tokens" => input, "output_tokens" => 10},
          routing_decision: %{
            "candidate_states" => [
              %{
                "backend" => @backend,
                "analytic_wait_ms" => actual_ms * 2,
                "latency_features" => %{
                  "input_tokens" => input,
                  "queue_depth" => queue,
                  "running_requests" => min(queue, 2),
                  "kv_usage" => nil,
                  "prefix_cache_match" => nil,
                  "in_flight_input_tokens" => input * queue
                }
              }
            ]
          },
          idempotency_key: :crypto.hash(:sha256, "latency-training-#{index}"),
          chain_id: "latency-training",
          chain_seq: index,
          row_hash: :crypto.hash(:sha256, "latency-training-row-#{index}"),
          hash_version: 1,
          inserted_at: requested_at
        }
      end

    Repo.insert_all(RequestRecord, rows)
  end
end
