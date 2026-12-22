defmodule IxwayWeb.MetricsHistoryTest do
  use ExUnit.Case, async: true

  alias IxwayWeb.MetricsHistory
  import Telemetry.Metrics

  setup %{test: test} do
    event = [:ixway, :history_test, test]

    metric =
      last_value("history.value",
        event_name: event,
        tags: [:route],
        unit: {:second, :millisecond}
      )

    other = last_value("history.other", event_name: event)

    server =
      start_supervised!({MetricsHistory, name: nil, metrics: [metric, other], max_points: 3})

    %{event: event, metric: metric, other: other, server: server}
  end

  test "keeps recent chronological points with dashboard label and unit conversion", ctx do
    for n <- 1..5 do
      :telemetry.execute(ctx.event, %{value: n}, %{route: "/#{n}"})
    end

    points = MetricsHistory.history(ctx.metric, ctx.server)
    assert Enum.map(points, & &1.measurement) == [3_000, 4_000, 5_000]
    assert Enum.map(points, & &1.label) == ["/3", "/4", "/5"]
    assert Enum.map(points, & &1.time) == Enum.sort(Enum.map(points, & &1.time))
    assert Enum.all?(points, &(Map.keys(&1) |> Enum.sort() == [:label, :measurement, :time]))
    assert MetricsHistory.history(ctx.other, ctx.server) == []
  end

  test "filters and missing or nonnumeric measurements do not create history", ctx do
    kept = last_value("history.kept", event_name: ctx.event, keep: & &1[:keep])
    server = start_supervised!({MetricsHistory, name: nil, metrics: [kept]}, id: :filtered)
    :telemetry.execute(ctx.event, %{kept: 1}, %{keep: false})
    :telemetry.execute(ctx.event, %{kept: "invalid"}, %{keep: true})
    :telemetry.execute(ctx.event, %{}, %{keep: true})
    assert MetricsHistory.history(kept, server) == []

    :telemetry.execute(ctx.event, %{kept: 7}, %{keep: true})
    assert [%{label: nil, measurement: 7}] = MetricsHistory.history(kept, server)
  end

  test "bounds points across changing labels and concurrent emitters", ctx do
    1..120
    |> Task.async_stream(fn n ->
      :telemetry.execute(ctx.event, %{value: n, other: n}, %{route: "/#{n}"})
    end)
    |> Stream.run()

    assert length(MetricsHistory.history(ctx.metric, ctx.server)) == 3
    assert length(MetricsHistory.history(ctx.other, ctx.server)) == 3
    assert {:message_queue_len, 0} = Process.info(ctx.server, :message_queue_len)
    :telemetry.execute(ctx.event, %{value: 999}, %{route: String.duplicate("x", 257)})
    refute Enum.any?(MetricsHistory.history(ctx.metric, ctx.server), &(&1.measurement == 999_000))
  end

  test "stopping the owner detaches its handler and restart has empty history", ctx do
    id = {MetricsHistory, ctx.server}
    assert Enum.any?(:telemetry.list_handlers(ctx.event), &(&1.id == id))
    :ok = stop_supervised(MetricsHistory)
    refute Enum.any?(:telemetry.list_handlers(ctx.event), &(&1.id == id))
    server = start_supervised!({MetricsHistory, name: nil, metrics: [ctx.metric]})
    assert MetricsHistory.history(ctx.metric, server) == []
    :telemetry.execute(ctx.event, %{value: 2}, %{route: "/new"})
    assert [%{measurement: 2_000}] = MetricsHistory.history(ctx.metric, server)
  end

  test "an event detaches a killed owner's stale handler", ctx do
    id = {MetricsHistory, ctx.server}
    monitor = Process.monitor(ctx.server)
    Process.exit(ctx.server, :kill)
    assert_receive {:DOWN, ^monitor, :process, _, :killed}
    :telemetry.execute(ctx.event, %{value: 1}, %{route: "/after-kill"})
    refute Enum.any?(:telemetry.list_handlers(ctx.event), &(&1.id == id))
  end
end
