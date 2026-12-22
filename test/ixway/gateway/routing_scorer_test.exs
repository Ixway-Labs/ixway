defmodule Ixway.Gateway.RoutingScorerTest do
  use ExUnit.Case, async: false

  alias Ixway.Gateway.RoutingScorer

  setup do
    RoutingScorer.reset()
    on_exit(&RoutingScorer.reset/0)
  end

  test "accepts only a finite, current artifact with a session-split held-out win" do
    artifact = artifact()

    assert {:error, :rejected} =
             RoutingScorer.put(artifact, evidence(accepted: false))

    assert {:error, :no_held_out_win} =
             RoutingScorer.put(artifact, evidence(ranked_score: 0.4, baseline_score: 0.5))

    assert {:error, :malformed} =
             RoutingScorer.put(
               %{artifact | weights: %{"input_tokens" => "NaN"}},
               evidence()
             )

    assert :ok = RoutingScorer.put(artifact, evidence())
  end

  test "ranks deterministically and returns replay inputs" do
    :ok = RoutingScorer.put(artifact(), evidence())

    candidates = [
      %{backend: "slow", model: "model"},
      %{backend: "fast", model: "model"}
    ]

    assert {:ranked, ranked, replay} =
             RoutingScorer.rank("ixway/standard", candidates, %{
               input_tokens: 100,
               max_output_tokens: 20,
               tool_count: 2
             })

    assert hd(ranked).backend == "fast"
    assert replay.artifact_generation == "routing-v1"
    assert replay.threshold == 0.1
    assert length(replay.scores) == 2
    assert replay.fallback == hd(candidates)
  end

  test "missing and expired artifacts fall back without raising" do
    assert :fallback = RoutingScorer.rank("ixway/missing", [], %{})

    expired = %{artifact() | expires_at: DateTime.add(DateTime.utc_now(), -1, :second)}
    assert {:error, :stale} = RoutingScorer.put(expired, evidence())
  end

  defp artifact do
    %{
      intent: "ixway/standard",
      generation: "routing-v1",
      threshold: 0.1,
      expires_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
      weights: %{"declared_rank" => -0.1, "input_tokens" => 0.001},
      target_bias: %{"fast:model" => 2.0, "slow:model" => 0.0}
    }
  end

  defp evidence(overrides \\ []) do
    Map.merge(
      %{
        accepted: true,
        split: :session,
        test_samples: 100,
        ranked_score: 0.7,
        baseline_score: 0.5
      },
      Map.new(overrides)
    )
  end
end
