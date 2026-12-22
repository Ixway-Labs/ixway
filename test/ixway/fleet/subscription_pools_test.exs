defmodule Ixway.Fleet.SubscriptionPoolsTest do
  use ExUnit.Case, async: true
  alias Ixway.Fleet.{SubscriptionPools, Traffic}

  test "pool latency uses measured samples, while unknown usage and prices retain coverage" do
    now = 100
    state = Traffic.new(now)
    state = Traffic.record(state, %{backend_id: "a", ttft_ms: 10, output_tokens: 4}, now)
    state = Traffic.record(state, %{backend_id: "b", ttft_ms: 100, output_tokens: 8}, now)
    state = Traffic.record(state, %{backend_id: "b", ttft_ms: 100}, now)
    state = Traffic.record(state, %{backend_id: "b"}, now)
    snapshot = Traffic.project(state, now)

    total =
      SubscriptionPools.aggregate_traffic([snapshot.backends["a"], snapshot.backends["b"], nil])

    assert total.count == 4
    assert total.ttft_samples == 3
    assert total.ttft_ms == 70
    assert total.output_tokens == 12
    assert total.usage_missing == 2
    assert total.unpriced == 4
    assert Enum.sum(total.series) == 4
    assert SubscriptionPools.aggregate_traffic([nil, nil]) == nil
  end
end
