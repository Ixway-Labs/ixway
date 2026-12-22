defmodule Ixway.Fleet.TrafficTest do
  use ExUnit.Case, async: true
  alias Ixway.Fleet.Traffic

  test "window drains at sixty seconds and means exclude missing measurements" do
    state = Traffic.new(100)
    state = Traffic.record(state, row(ttft_ms: 100, duration_ms: 400, output_tokens: 25), 100)
    state = Traffic.record(state, row(ttft_ms: nil, duration_ms: 600, output_tokens: nil), 101)
    stats = Traffic.project(state, 102).backends["cloud"]
    assert stats.count == 2
    assert stats.ttft_ms == 100
    assert stats.ttft_samples == 1
    assert stats.duration_ms == 500
    assert stats.output_tokens == 25
    assert stats.usage_missing == 1
    assert Enum.sum(stats.series) == 2
    assert Traffic.project(state, 160).backends["cloud"].count == 1
    assert Traffic.project(state, 161).backends == %{}
  end

  test "unpriced and interrupted outcomes remain visible beside the priced subtotal" do
    state = Traffic.new(0)
    state = Traffic.record(state, row(cost_usd: "0.125", unpriced: false), 0)
    state = Traffic.record(state, row(cost_usd: "9.00", unpriced: true, interrupted: true), 0)
    state = Traffic.record(state, row(cost_usd: nil, unpriced: false, http_status: 503), 0)
    state = Traffic.record(state, row(status: "upstream_error", http_status: nil), 0)
    stats = Traffic.project(state, 0).backends["cloud"]
    assert Decimal.equal?(stats.cost, "0.125")
    assert stats.unpriced == 3
    assert stats.errors == 3
  end

  test "the parts no price declared are counted beside the priced subtotal" do
    state = Traffic.new(0)
    state = Traffic.record(state, row(cost_usd: "0.50", unpriced: false), 0)

    state =
      Traffic.record(
        state,
        row(cost_usd: "1.25", unpriced: false, cost_basis: "estimated_api_equivalent"),
        0
      )

    state =
      Traffic.record(state, row(cost_usd: "0", unpriced: false, cost_basis: "policy_zero"), 0)

    state =
      Traffic.record(
        state,
        row(cost_usd: "0", unpriced: false, cost_provenance: "local_default"),
        0
      )

    stats = Traffic.project(state, 0).backends["cloud"]
    assert Decimal.equal?(stats.cost, "1.75")
    assert stats.estimated_rows == 1
    assert Decimal.equal?(stats.estimated_cost_usd, "1.25")
    assert stats.policy_zero_rows == 2
    assert stats.unpriced == 0
  end

  test "the error series is a rate per second, and a quiet second has none" do
    state = Traffic.new(0)
    state = Traffic.record(state, row(http_status: 503), 58)
    state = Traffic.record(state, row([]), 58)
    state = Traffic.record(state, row([]), 59)
    series = Traffic.project(state, 59).backends["cloud"].error_series

    assert length(series) == 60
    assert Enum.at(series, 58) == 0.5
    assert Enum.at(series, 59) == 0.0
    assert Enum.at(series, 0) == nil
  end

  test "destination bound discloses omission and expired identities release capacity" do
    state =
      Enum.reduce(1..512, Traffic.new(0), fn id, state ->
        Traffic.record(state, row(backend_id: "b#{id}"), 0)
      end)

    state = Traffic.record(state, row(backend_id: "overflow"), 0)
    assert Traffic.project(state, 0).omitted == 1
    assert map_size(state.buckets) == 512
    state = state |> Traffic.prune(60) |> Traffic.record(row(backend_id: "new"), 60)
    assert Map.keys(Traffic.project(state, 60).backends) == ["new"]
  end

  test "collector consumes the existing settlement topic without a viewer" do
    name = :fleet_traffic_test
    pid = start_supervised!({Traffic, name: name})

    Phoenix.PubSub.broadcast(
      Ixway.PubSub,
      Ixway.Observe.tail_topic(),
      {:gateway_request, row(output_tokens: 37)}
    )

    send(
      pid,
      {:tail_digest, %{rows: [row(output_tokens: 37)], started: [], closed: [], dropped: 0}}
    )

    assert {:ok, snapshot} = Traffic.snapshot(name)
    assert snapshot.backends["cloud"].output_tokens == 37
    assert snapshot.backends["cloud"].count == 1
    assert {:error, :unavailable} = Traffic.snapshot(:missing_traffic_collector)
  end

  test "per-backend buckets stay bounded even before a sweep is processed" do
    state = Enum.reduce(0..120, Traffic.new(0), &Traffic.record(&2, row(output_tokens: 1), &1))
    assert map_size(state.buckets["cloud"]) == 60
    assert Traffic.project(state, 120).backends["cloud"].output_tokens == 60
  end

  defp row(attrs) do
    Map.merge(%{backend_id: "cloud", unpriced: true, http_status: 200}, Map.new(attrs))
  end
end
