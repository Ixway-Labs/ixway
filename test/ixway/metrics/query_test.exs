defmodule Ixway.Metrics.QueryTest do
  # The registry is one named ETS table shared by the node — same rule as
  # the main metrics suite.
  use ExUnit.Case, async: false

  alias Ixway.Metrics
  alias Ixway.Metrics.Query

  setup do
    Metrics.reset()
    Query.attach()
    :ok
  end

  defp series(name, labels) do
    labels = Enum.sort(labels)
    Enum.find(Metrics.snapshot(), &(&1.name == name and &1.labels == labels))
  end

  test "folds query runs into the three query series, and a busy refusal takes no time" do
    ms = System.convert_time_unit(40, :millisecond, :native)

    :telemetry.execute(
      [:ixway, :query, :run],
      %{duration: ms, rows: 12},
      %{entity: :requests, outcome: :ok, result_id: "r1", user: :anonymous}
    )

    :telemetry.execute(
      [:ixway, :query, :run],
      %{duration: 0, rows: 0},
      %{entity: :requests, outcome: :busy, result_id: nil, user: :anonymous}
    )

    :telemetry.execute(
      [:ixway, :query, :run],
      %{duration: ms, rows: 0},
      %{entity: :sessions, outcome: :timeout, result_id: "r2", user: :anonymous}
    )

    assert series("ixway_query_runs_total", entity: "requests", outcome: "ok").value == 1
    assert series("ixway_query_runs_total", entity: "requests", outcome: "busy").value == 1
    assert series("ixway_query_runs_total", entity: "sessions", outcome: "timeout").value == 1
    assert series("ixway_query_rows_total", entity: "requests").value == 12
    refute series("ixway_query_rows_total", entity: "sessions")

    assert %{count: 2, sum: sum} = series("ixway_query_run_seconds", [])
    assert_in_delta sum, 0.08, 0.001
  end

  test "the three names are defined with bounded labels" do
    defs = Metrics.definitions()
    assert defs["ixway_query_runs_total"].labels == [:entity, :outcome]
    assert defs["ixway_query_run_seconds"].type == :histogram
    assert defs["ixway_query_rows_total"].labels == [:entity]
  end
end
