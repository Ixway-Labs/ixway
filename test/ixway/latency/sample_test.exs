defmodule Ixway.Latency.SampleTest do
  use ExUnit.Case, async: true

  alias Ixway.Latency.Sample

  @dispatch ~U[2026-11-20 10:00:00.000000Z]

  defp row(overrides \\ []) do
    first = DateTime.add(@dispatch, 400, :millisecond)

    Map.merge(
      %{
        status: "ok",
        http_status: 200,
        stream: true,
        interrupted: false,
        request_subclass: nil,
        routing_decision: nil,
        requested_at: DateTime.add(@dispatch, -50, :millisecond),
        upstream_started_at: @dispatch,
        first_byte_at: first,
        completed_at: DateTime.add(first, 2, :second),
        usage: %{"output_tokens" => 200}
      },
      Map.new(overrides)
    )
  end

  test "a streaming success adds first-byte time and a token-weighted rate" do
    counters = Sample.fold([row(), row(usage: %{"output_tokens" => 600})])

    assert counters.stream_speed_rows == 2
    assert_in_delta counters.stream_first_byte_ms, 800.0, 0.001
    assert counters.throughput_rows == 2
    assert counters.throughput_tokens == 800
    assert_in_delta counters.throughput_seconds, 4.0, 0.001
    # 800 tokens over 4 s: the long response dominates the mean.
    assert_in_delta counters.throughput_tokens / counters.throughput_seconds, 200.0, 0.001
    assert counters.unary_speed_rows == 0
  end

  test "a non-streaming success adds only its total duration" do
    counters = Sample.fold([row(stream: false), row(stream: nil)])

    assert counters.unary_speed_rows == 2
    assert_in_delta counters.unary_duration_ms, 4800.0, 0.001
    assert counters.stream_speed_rows == 0
    assert counters.throughput_rows == 0
  end

  test "a stream without output tokens or generation time counts first byte, not rate" do
    first = DateTime.add(@dispatch, 400, :millisecond)

    counters =
      Sample.fold([
        row(usage: %{}),
        row(usage: %{"output_tokens" => 0}),
        row(usage: %{"output_tokens" => 12.5}),
        row(completed_at: first)
      ])

    assert counters.stream_speed_rows == 4
    assert counters.throughput_rows == 0
    assert counters.throughput_tokens == 0
  end

  test "failures, interruptions, probes, cache hits and disordered timestamps never count" do
    rows = [
      row(status: "upstream_error"),
      row(http_status: 500),
      row(http_status: nil),
      row(interrupted: true),
      row(request_subclass: "probe"),
      row(routing_decision: %{semantic_cache: %{verdict: :exact_hit}}),
      row(routing_decision: %{"semantic_cache" => %{"verdict" => "similarity_hit"}}),
      row(first_byte_at: nil),
      row(upstream_started_at: DateTime.add(@dispatch, 1, :second)),
      row(requested_at: DateTime.add(@dispatch, 1, :second)),
      row(completed_at: @dispatch)
    ]

    assert Enum.all?(rows, &(Sample.timings(&1) == :ineligible))
    assert Sample.fold(rows) == Sample.fold([])
  end

  test "a semantic-cache miss is still a provider sample" do
    assert {:ok, _, _, _} =
             Sample.timings(row(routing_decision: %{semantic_cache: %{verdict: :miss}}))
  end
end
