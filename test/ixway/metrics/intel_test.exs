defmodule Ixway.Metrics.IntelTest do
  # The registry is one named ETS table shared by the node — same rule as
  # the main metrics suite.
  use ExUnit.Case, async: false

  alias Ixway.Metrics
  alias Ixway.Metrics.Intel

  setup do
    Metrics.reset()
    Intel.attach()
    :ok
  end

  defp series(name, labels) do
    labels = Enum.sort(labels)
    Enum.find(Metrics.snapshot(), &(&1.name == name and &1.labels == labels))
  end

  test "folds the intel telemetry into the intel series" do
    :telemetry.execute([:ixway, :intel, :inference], %{count: 2}, %{})
    :telemetry.execute([:ixway, :intel, :inference_stop], %{count: 2, duration_ms: 40}, %{})
    :telemetry.execute([:ixway, :intel, :fingerprinted], %{count: 3}, %{})

    :telemetry.execute(
      [:ixway, :intel, :ladder],
      %{count: 1},
      %{rung: :local, tier: :turn}
    )

    :telemetry.execute(
      [:ixway, :intel, :ladder],
      %{count: 1},
      %{rung: :escalated, tier: :turn}
    )

    :telemetry.execute([:ixway, :intel, :contributed], %{count: 1}, %{})
    :telemetry.execute([:ixway, :intel, :contribution_failed], %{count: 1}, %{})
    :telemetry.execute([:ixway, :intel, :serving_up], %{count: 1}, %{})

    # One attempt event per embed call, whatever the batch size — the
    # iron-rule tripwire exported as a counter.
    assert series("ixway_intel_inference_total", []).value == 1

    duration = series("ixway_intel_inference_seconds", [])
    assert duration.count == 1
    assert_in_delta duration.sum, 0.04, 1.0e-9

    assert series("ixway_intel_fingerprints_total", []).value == 3
    assert series("ixway_intel_ladder_total", rung: "local", tier: "turn").value == 1
    assert series("ixway_intel_ladder_total", rung: "escalated", tier: "turn").value == 1
    assert series("ixway_intel_contributions_total", outcome: "sent").value == 1
    assert series("ixway_intel_contributions_total", outcome: "failed").value == 1
    assert series("ixway_intel_serving_events_total", event: "up").value == 1
  end
end
