defmodule Ixway.Observe.PerformanceTest do
  use Ixway.DataCase, async: false

  alias Ixway.Observe.{Performance, RequestRecord}
  alias Ixway.Repo

  defp insert!(attrs) do
    at = Keyword.fetch!(attrs, :at)

    %RequestRecord{
      status: Keyword.get(attrs, :status, "ok"),
      http_status: Keyword.get(attrs, :http_status, 200),
      interrupted: false,
      requested_at: at,
      inserted_at: at,
      upstream_started_at: ms_after(at, attrs[:added_ms]),
      first_byte_at:
        attrs[:upstream_ms] && ms_after(ms_after(at, attrs[:added_ms]), attrs[:upstream_ms]),
      backend_id: Keyword.get(attrs, :backend, "perf-a"),
      routing_decision: attrs[:routing_decision],
      chain_id: "perf-#{System.unique_integer([:positive])}",
      chain_seq: 1,
      idempotency_key: :crypto.strong_rand_bytes(32),
      row_hash: :crypto.strong_rand_bytes(32),
      unpriced: true
    }
    |> Repo.insert!()
  end

  defp ms_after(_at, nil), do: nil
  defp ms_after(at, ms), do: DateTime.add(at, ms * 1000, :microsecond)

  setup do
    {:ok, now: DateTime.utc_now()}
  end

  test "added and upstream percentiles are computed in SQL over the window", %{now: now} do
    at = DateTime.add(now, -2, :hour)

    for {added, upstream} <- [{10, 100}, {20, 200}, {30, 300}, {40, 400}, {50, 500}] do
      insert!(at: at, added_ms: added, upstream_ms: upstream)
    end

    report = Performance.report(hours: 24, now: now)

    assert_in_delta report.summary.added_p50, 30.0, 0.01
    assert_in_delta report.summary.added_p95, 48.0, 0.01
    assert report.summary.requests == 5
    assert report.summary.error_rate == 0.0

    [backend] = report.backends
    assert backend.backend_id == "perf-a"
    assert_in_delta backend.upstream_p50, 300.0, 0.01
    assert_in_delta backend.upstream_p95, 480.0, 0.01

    assert [%{requests: 5} = point] = report.series
    assert_in_delta point.added_p50, 30.0, 0.01
    assert report.bucket == :hour
  end

  test "a request without the timestamps has no value for that timing, and an empty window is nil",
       %{now: now} do
    at = DateTime.add(now, -1, :hour)
    insert!(at: at, added_ms: nil, upstream_ms: nil, status: "gateway_error", http_status: 500)

    report = Performance.report(hours: 24, now: now)
    assert report.summary.requests == 1
    assert report.summary.added_p50 == nil
    assert report.summary.added_p95 == nil
    assert [%{upstream_p50: nil, upstream_p95: nil}] = report.backends

    empty = Performance.report(hours: 1, now: DateTime.add(now, -30, :day))
    assert empty.summary.requests == 0
    assert empty.summary.added_p50 == nil
    assert empty.summary.error_rate == nil
    assert empty.series == []
    assert empty.backends == []
    assert empty.failures == []
  end

  test "failures split into errors, failovers and 429s without overlap", %{now: now} do
    at = DateTime.add(now, -3, :hour)
    insert!(at: at, added_ms: 5, upstream_ms: 5)
    insert!(at: at, added_ms: 5, status: "upstream_error", http_status: 502)
    insert!(at: at, added_ms: 5, status: "gateway_error", http_status: 429)

    insert!(
      at: at,
      added_ms: 5,
      upstream_ms: 5,
      routing_decision: %{"attempts" => [%{"outcome" => "a"}, %{"outcome" => "b"}]}
    )

    insert!(at: at, added_ms: 5, upstream_ms: 5, routing_decision: %{"attempts" => [%{}]})

    report = Performance.report(hours: 24, now: now)

    assert %{requests: 5, errors: 1, rate_limited: 1, failovers: 1} = report.summary
    assert_in_delta report.summary.error_rate, 2 / 5, 1.0e-9
    assert [%{errors: 1, rate_limited: 1, failovers: 1}] = report.failures
    assert [%{backend_id: "perf-a", errors: 1, rate_limited: 1}] = report.backends
  end

  test "the window is capped at seven days and the series is by day beyond 48 hours", %{now: now} do
    insert!(at: DateTime.add(now, -6, :day), added_ms: 10, upstream_ms: 10)
    insert!(at: DateTime.add(now, -8, :day), added_ms: 10, upstream_ms: 10)

    report = Performance.report(hours: 24 * 30, now: now)

    assert report.hours == 168
    assert report.summary.requests == 1
    assert report.bucket == :day
    assert DateTime.diff(report.to, report.from, :hour) == 168
    assert Performance.max_hours() == 168
  end
end
