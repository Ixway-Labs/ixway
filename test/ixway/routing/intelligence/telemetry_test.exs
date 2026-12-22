defmodule Ixway.Routing.Intelligence.TelemetryTest do
  use ExUnit.Case, async: false
  alias Ixway.Metrics
  alias Ixway.Metrics.Exposition
  alias Ixway.Routing.Intelligence.Telemetry

  test "new timing histograms preserve existing names, convert units and omit unavailable stages" do
    Metrics.reset()
    on_exit(fn -> Metrics.reset() end)

    Telemetry.judgment(%{
      purpose: "answer",
      verdict: "ready",
      source: "live",
      timings: %{"judge_ms" => 125, "queue_wait_ms" => nil}
    })

    Telemetry.routing(%{
      feature_values: %{
        routing_us: 250,
        system_one_observer: %{"arm" => "shadow", "applied" => false, "dispatch_changed" => false}
      }
    })

    Metrics.observe("ixway_gateway_added_ttft_seconds", [egress_path: "passthrough"], 0.001)
    rendered = Exposition.render(:prometheus) |> IO.iodata_to_binary()
    assert rendered =~ "ixway_gateway_added_ttft_seconds"

    assert rendered =~
             ~s(ixway_system_one_stage_seconds_sum{purpose="answer",stage="judge_ms"} 0.125)

    [_, value] = Regex.run(~r/ixway_gateway_routing_seconds_sum ([^\n]+)/, rendered)
    assert {0.00025, ""} = Float.parse(value)
    refute rendered =~ ~s(stage="queue_wait_ms")
    assert rendered =~ ~s(ixway_system_one_decisions_total{arm="shadow",outcome="observed"} 1)
  end
end
