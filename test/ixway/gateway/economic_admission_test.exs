defmodule Ixway.Gateway.EconomicAdmissionTest do
  use ExUnit.Case, async: false

  alias Ixway.Gateway.EconomicAdmission

  setup do
    EconomicAdmission.reset()
    on_exit(&EconomicAdmission.reset/0)
  end

  test "requires learned latency, real strata, and a session-held-out win" do
    assert {:error, :latency_not_accepted} =
             EconomicAdmission.put(artifact(), evidence(latency_model_accepted: false))

    assert {:error, :insufficient_strata} =
             EconomicAdmission.put(artifact(), evidence(strata: [%{depth: 0, samples: 100}]))

    assert {:error, :no_held_out_win} =
             EconomicAdmission.put(
               artifact(),
               evidence(objective_score: 0.4, baseline_score: 0.5)
             )

    assert :ok = EconomicAdmission.put(artifact(), evidence())
  end

  test "keeps latency classes heterogeneous and decisions replayable" do
    :ok = EconomicAdmission.put(artifact(), evidence())

    assert {:admit, interactive} =
             EconomicAdmission.decide(%{
               priority: :interactive,
               inflight: 1,
               input_tokens: 100
             })

    assert interactive.objective == :weighted_slo_breach_cost
    assert interactive.verdict == :admit

    assert {:queue, 10, batch} =
             EconomicAdmission.decide(%{priority: :batch, inflight: 2, input_tokens: 100})

    assert batch.verdict == :queue

    assert {:refuse, refused} =
             EconomicAdmission.decide(%{priority: :batch, inflight: 5, input_tokens: 100})

    assert refused.verdict == :refuse
    assert refused.artifact_generation == "admission-v1"
  end

  test "aging prevents starvation, cancellation removes waiters, and peer depth is soft state" do
    now = 10_000

    waiters = [
      %{ref: :new_interactive, priority: :interactive, enqueued_at_ms: now},
      %{ref: :old_batch, priority: :batch, enqueued_at_ms: now - 30_000}
    ]

    assert [old, _new] = EconomicAdmission.order_waiters(waiters, now)
    assert old.ref == :old_batch
    assert [%{ref: :old_batch}] = EconomicAdmission.cancel(waiters, :new_interactive)
    assert EconomicAdmission.total_depth(2, %{"node-a" => 3, "node-b" => :unknown}) == 5
  end

  test "missing artifacts deterministically admit" do
    assert {:admit, %{reason: :artifact_unavailable}} =
             EconomicAdmission.decide(%{priority: :batch, inflight: 100, input_tokens: 100})
  end

  defp artifact do
    %{
      generation: "admission-v1",
      objective: :weighted_slo_breach_cost,
      expires_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
      coefficients: %{base: 0.0, inflight: 1.0, input_tokens: 0.0},
      class_weights: %{critical: 0.2, interactive: 0.5, batch: 1.0},
      queue_threshold: 2.0,
      refuse_threshold: 4.0,
      queue_ms: 10
    }
  end

  defp evidence(overrides \\ []) do
    Map.merge(
      %{
        accepted: true,
        latency_model_accepted: true,
        split: :session,
        objective_score: 0.7,
        baseline_score: 0.5,
        strata: [
          %{depth: 0, samples: 100},
          %{depth: 1, samples: 100},
          %{depth: 2, samples: 100}
        ]
      },
      Map.new(overrides)
    )
  end
end
