defmodule IxwayWeb.TelemetryTest do
  use ExUnit.Case, async: false

  alias Ixway.Metrics
  alias IxwayWeb.{MetricsHistory, Telemetry}
  @sample [:ixway, :dashboard, :sample]

  setup do
    Ixway.GlobalState.isolate()
    owner = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      id,
      [@sample, [:ixway, :repo, :query]],
      fn event, values, _, _ -> send(owner, {event, values}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    :ok
  end

  test "charts aggregate existing counters and weighted means without database queries" do
    Metrics.inc("ixway_gateway_requests_total", [backend: "a"], 3)
    Metrics.inc("ixway_gateway_requests_total", [backend: "b"], 4)
    Metrics.inc("ixway_ledger_rows_total", [], 5)
    Metrics.inc("ixway_tokens_total", [kind: "input", backend: "a"], 10)
    Metrics.inc("ixway_tokens_total", [kind: "input", backend: "b"], 20)
    Metrics.inc("ixway_tokens_total", [kind: "output"], 7)
    Metrics.inc("ixway_tokens_total", [kind: "cache_read"], 90)
    Metrics.add_micro("ixway_spend_usd_total", [], 1.25)
    Metrics.inc("ixway_unpriced_requests_total", [], 2)
    Metrics.observe("ixway_gateway_added_ttft_seconds", [egress_path: "a"], 0.010)
    Metrics.observe("ixway_gateway_added_ttft_seconds", [egress_path: "a"], 0.010)
    Metrics.observe("ixway_gateway_added_ttft_seconds", [egress_path: "b"], 0.040)
    Metrics.add_micro("ixway_gateway_relay_seconds_total", [egress_path: "a"], 0.010)
    Metrics.inc("ixway_gateway_relay_chunks_total", [egress_path: "a"], 2)
    Metrics.add_micro("ixway_gateway_relay_seconds_total", [egress_path: "b"], 0.010)
    Metrics.inc("ixway_gateway_relay_chunks_total", [egress_path: "b"], 8)

    Telemetry.poll_metrics()
    assert_received {@sample, sample}
    assert sample.requests == 7
    assert sample.ledger_rows == 5
    assert sample.input_tokens == 30
    assert sample.output_tokens == 7
    assert sample.priced_spend == 1.25
    assert sample.unpriced == 2
    assert_in_delta sample.added_ttft, 20.0, 0.0001
    assert_in_delta sample.relay, 2.0, 0.0001
    refute_received {[:ixway, :repo, :query], _}
  end

  test "idle counters are zero while unmeasured latency stays absent" do
    Telemetry.poll_metrics()
    assert_received {@sample, sample}
    assert sample.requests == 0
    assert sample.priced_spend == 0
    refute Map.has_key?(sample, :added_ttft)
    refute Map.has_key?(sample, :upstream_ttft)
    refute Map.has_key?(sample, :relay)
  end

  test "the configured dashboard metrics receive samples and history" do
    metrics = Telemetry.metrics()
    server = start_supervised!({MetricsHistory, name: nil, metrics: metrics})
    metric = Enum.find(metrics, &(&1.name == [:ixway, :requests]))
    assert metric.reporter_options[:nav] == "ixway"
    assert Enum.any?(metrics, &(&1.event_name == [:ixway, :repo, :query]))
    assert Enum.any?(metrics, &(&1.event_name == [:vm, :memory]))
    Metrics.inc("ixway_gateway_requests_total", [], 6)
    Telemetry.poll_metrics()
    assert [%{measurement: 6, label: nil}] = MetricsHistory.history(metric, server)
    # Fresh metric definitions from the router's callback resolve the same ring.
    fresh = Enum.find(Telemetry.metrics(), &(&1.name == metric.name))
    assert MetricsHistory.history(fresh, server) == MetricsHistory.history(metric, server)

    refute Process.whereis(MetricsHistory),
           "test/production boot unexpectedly enabled dev history"
  end
end
