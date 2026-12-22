defmodule Ixway.MetricsTest do
  # The registry is one named ETS table shared by the node, so these reset it
  # and cannot run beside each other.
  use ExUnit.Case, async: false

  alias Ixway.Metrics
  alias Ixway.Metrics.{Exposition, Gateway, Ledger}
  alias Ixway.Observe.Envelope

  setup do
    Metrics.reset()
    :ok
  end

  defp series(name, labels) do
    labels = Enum.sort(labels)
    Enum.find(Metrics.snapshot(), &(&1.name == name and &1.labels == labels))
  end

  defp envelope(fields) do
    base = %{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: ~U[2026-08-06 12:00:00.000000Z],
      upstream_started_at: ~U[2026-08-06 12:00:00.002000Z],
      first_byte_at: ~U[2026-08-06 12:00:00.502000Z],
      completed_at: ~U[2026-08-06 12:00:01.002000Z],
      status: :ok,
      http_status: 200,
      backend_id: "anthropic",
      egress_path: :passthrough,
      stream: true,
      relay: %{us: 4_000, chunks: 200}
    }

    struct!(Envelope, Map.merge(base, Map.new(fields)))
  end

  describe "counters" do
    test "accumulate per label set and keep label sets apart" do
      Metrics.inc("ixway_gateway_streams_total", egress_path: "passthrough")
      Metrics.inc("ixway_gateway_streams_total", egress_path: "passthrough", by: nil)
      Metrics.inc("ixway_gateway_streams_total", [egress_path: "passthrough"], 3)
      Metrics.inc("ixway_gateway_streams_total", egress_path: "req_llm")

      assert series("ixway_gateway_streams_total", egress_path: "passthrough").value == 4
      assert series("ixway_gateway_streams_total", egress_path: "req_llm").value == 1
    end

    test "label order does not create a second series" do
      Metrics.inc("ixway_tokens_total", model: "a", backend: "b", kind: "input")
      Metrics.inc("ixway_tokens_total", kind: "input", backend: "b", model: "a")

      matching = Enum.filter(Metrics.snapshot(), &(&1.name == "ixway_tokens_total"))
      assert [%{value: 2}] = matching
    end

    test "seconds and USD counters carry millionths and render scaled" do
      Metrics.add_micro("ixway_spend_usd_total", [model: "m", backend: "b"], 0.000_25)
      Metrics.add_micro("ixway_spend_usd_total", [model: "m", backend: "b"], 0.000_75)

      assert series("ixway_spend_usd_total", model: "m", backend: "b").value == 0.001
    end

    test "execution ingest and export outcomes stay low-cardinality" do
      :telemetry.execute([:ixway, :execution, :span], %{count: 2}, %{event: :accepted})

      :telemetry.execute(
        [:ixway, :execution, :sampling],
        %{count: 1},
        %{retention: :structural, content: :omitted, reason: :structural_only}
      )

      :telemetry.execute([:ixway, :execution, :ingest], %{count: 1}, %{outcome: :rate_limited})
      :telemetry.execute([:ixway, :execution, :export], %{count: 1}, %{event: :transport_error})

      assert series("ixway_execution_spans_total", event: "accepted").value == 2

      assert series("ixway_execution_sampling_total",
               retention: "structural",
               content: "omitted",
               reason: "structural_only"
             ).value == 1

      assert series("ixway_execution_ingest_batches_total", outcome: "rate_limited").value ==
               1

      assert series("ixway_execution_exports_total", outcome: "transport_error").value == 1
    end
  end

  describe "histograms" do
    test "bucket the observation, count it, and sum it" do
      for value <- [0.000_01, 0.000_2, 0.002, 5.0] do
        Metrics.observe("ixway_gateway_added_ttft_seconds", [egress_path: "passthrough"], value)
      end

      histogram = series("ixway_gateway_added_ttft_seconds", egress_path: "passthrough")

      assert histogram.count == 4
      assert_in_delta histogram.sum, 5.00221, 0.00001

      # Cumulative, and the last declared bound does not swallow the 5.0
      # observation — that one is only in `_count`, i.e. `+Inf`.
      assert {0.000_05, 1} in histogram.buckets
      assert {0.000_25, 2} in histogram.buckets
      assert {1.0, 3} = List.last(histogram.buckets)
    end

    test "an observation past the last bucket still counts" do
      Metrics.observe("ixway_gateway_relay_seconds_per_chunk", [egress_path: "x"], 10.0)
      histogram = series("ixway_gateway_relay_seconds_per_chunk", egress_path: "x")

      assert histogram.count == 1
      assert {_bound, 0} = List.last(histogram.buckets)
      assert histogram.sum == 10.0
    end
  end

  describe "the series cap" do
    test "drops new label sets past the cap and says so" do
      Application.put_env(:ixway, Metrics, max_series: 3)
      on_exit(fn -> Application.delete_env(:ixway, Metrics) end)

      for i <- 1..50, do: Metrics.inc("ixway_gateway_diverted_total", backend: "b#{i}")

      diverted = Enum.filter(Metrics.snapshot(), &(&1.name == "ixway_gateway_diverted_total"))
      dropped = series("ixway_metrics_dropped_series_total", [])

      assert length(diverted) < 50
      assert dropped.value > 0
    end
  end

  describe "the gateway feed" do
    test "records a settled streaming request across every derived metric" do
      Gateway.record(envelope([]))

      assert series("ixway_gateway_requests_total",
               ingress_dialect: "anthropic",
               egress_path: "passthrough",
               backend: "anthropic",
               status: "ok"
             ).value == 1

      assert series("ixway_gateway_upstream_responses_total", backend: "anthropic", code: "2xx").value ==
               1

      assert series("ixway_gateway_streams_total", egress_path: "passthrough").value == 1

      # 2ms added, 500ms upstream, 1002ms end to end — read straight off the
      # envelope's four timestamps.
      assert series("ixway_gateway_added_ttft_seconds", egress_path: "passthrough").sum == 0.002
      assert series("ixway_gateway_upstream_ttft_seconds", egress_path: "passthrough").sum == 0.5

      assert series("ixway_gateway_request_duration_seconds", egress_path: "passthrough").sum ==
               1.002
    end

    test "reports per-chunk relay as both a ranked histogram and an exact pair" do
      Gateway.record(envelope(relay: %{us: 4_000, chunks: 200}))
      Gateway.record(envelope(relay: %{us: 30_000, chunks: 200}))

      histogram = series("ixway_gateway_relay_seconds_per_chunk", egress_path: "passthrough")
      total = series("ixway_gateway_relay_seconds_total", egress_path: "passthrough")
      chunks = series("ixway_gateway_relay_chunks_total", egress_path: "passthrough")

      # One observation per response, of that response's mean chunk cost:
      # 20µs and 150µs.
      assert histogram.count == 2
      assert_in_delta histogram.sum, 0.000_17, 0.000_001

      # The counter pair is the exact fleet mean: 34ms over 400 chunks.
      assert_in_delta total.value, 0.034, 0.000_001
      assert chunks.value == 400
      assert_in_delta total.value / chunks.value, 0.000_085, 0.000_001
    end

    test "labels the translation path separately from passthrough" do
      Gateway.record(envelope(egress_path: :passthrough))
      Gateway.record(envelope(egress_path: :req_llm, relay: %{us: 90_000, chunks: 200}))

      passthrough = series("ixway_gateway_relay_seconds_total", egress_path: "passthrough")
      translation = series("ixway_gateway_relay_seconds_total", egress_path: "req_llm")

      assert_in_delta passthrough.value, 0.004, 0.000_001
      assert_in_delta translation.value, 0.09, 0.000_001
    end

    test "a request that never reached upstream observes no upstream latency" do
      Gateway.record(
        envelope(
          status: :gateway_error,
          http_status: 503,
          backend_id: nil,
          upstream_started_at: nil,
          first_byte_at: nil,
          stream: false,
          relay: %{us: 0, chunks: 0}
        )
      )

      assert series("ixway_gateway_requests_total",
               ingress_dialect: "anthropic",
               egress_path: "passthrough",
               backend: "none",
               status: "gateway_error"
             ).value == 1

      assert series("ixway_gateway_added_ttft_seconds", egress_path: "passthrough") == nil
      assert series("ixway_gateway_upstream_ttft_seconds", egress_path: "passthrough") == nil
      assert series("ixway_gateway_relay_chunks_total", egress_path: "passthrough") == nil
      assert series("ixway_gateway_streams_total", egress_path: "passthrough") == nil
    end

    test "folds the telemetry events the request path already fires" do
      :telemetry.execute([:ixway, :gateway, :shed], %{count: 1}, %{reason: :queue_depth})
      :telemetry.execute([:ixway, :gateway, :diverted], %{count: 1}, %{backend_id: "ollama"})

      :telemetry.execute([:ixway, :observe, :envelope_dropped], %{count: 1}, %{
        reason: Ecto.ConstraintError
      })

      assert series("ixway_gateway_shed_total", reason: "queue_depth").value == 1
      # The diversion event says `backend_id`; the exposition says `backend`,
      # so a scrape joins across metrics.
      assert series("ixway_gateway_diverted_total", backend: "ollama").value == 1

      assert series("ixway_observe_envelope_dropped_total", reason: "Elixir.Ecto.ConstraintError").value ==
               1
    end

    test "folds the shaping channel's events: retrievals by outcome, lossy folds refused" do
      :telemetry.execute([:ixway, :shape, :retrieve], %{count: 1}, %{outcome: :hit})
      :telemetry.execute([:ixway, :shape, :retrieve], %{count: 1}, %{outcome: :miss})
      :telemetry.execute([:ixway, :shape, :retrieve], %{count: 1}, %{outcome: :miss})

      :telemetry.execute([:ixway, :shape, :lossy_rejected], %{count: 1}, %{
        family: :extractive_text,
        reason: :store_full
      })

      # The hit series is what proves a lossy family usable: the agent could
      # redeem what it dropped.
      assert series("ixway_shape_retrieve_total", outcome: "hit").value == 1
      assert series("ixway_shape_retrieve_total", outcome: "miss").value == 2

      assert series("ixway_shape_lossy_rejected_total",
               family: "extractive_text",
               reason: "store_full"
             ).value == 1
    end
  end

  describe "the ledger feed" do
    test "counts tokens by kind, spend, savings and unpriced rows" do
      Ledger.record_row(%{
        resolved_model: "claude-haiku-4-5",
        backend_id: "anthropic",
        usage: %{
          "input_tokens" => 472,
          "output_tokens" => 89,
          "cache_read_tokens" => 1_800,
          "cache_write_5m_tokens" => 10,
          "cache_write_1h_tokens" => 5
        },
        cost_usd: Decimal.new("0.001250"),
        saving_usd: Decimal.new("0.004000"),
        unpriced: false
      })

      labels = [model: "claude-haiku-4-5", backend: "anthropic"]

      assert series("ixway_tokens_total", [{:kind, "input"} | labels]).value == 472
      assert series("ixway_tokens_total", [{:kind, "output"} | labels]).value == 89
      assert series("ixway_tokens_total", [{:kind, "cache_read"} | labels]).value == 1_800
      # The two cache-write TTLs sum into one kind: they are priced
      # differently, so exposing them as label values would invite summing
      # tokens that cost different amounts.
      assert series("ixway_tokens_total", [{:kind, "cache_write"} | labels]).value == 15
      assert series("ixway_spend_usd_total", labels).value == 0.00125
      assert series("ixway_savings_usd_total", labels).value == 0.004
      assert series("ixway_unpriced_requests_total", labels) == nil
      assert series("ixway_ledger_rows_total", []).value == 1
    end

    test "an unpriced row is counted as unpriced, not as zero spend" do
      Ledger.record_row(%{
        resolved_model: "gemma4:12b",
        backend_id: "ollama",
        usage: %{"input_tokens" => 100, "output_tokens" => 20},
        cost_usd: nil,
        saving_usd: nil,
        unpriced: true
      })

      labels = [model: "gemma4:12b", backend: "ollama"]

      assert series("ixway_unpriced_requests_total", labels).value == 1
      assert series("ixway_spend_usd_total", labels) == nil
      assert series("ixway_tokens_total", [{:kind, "input"} | labels]).value == 100
    end

    test "an unknown token count contributes nothing rather than a zero" do
      Ledger.record_row(%{
        resolved_model: "m",
        backend_id: "b",
        usage: %{"input_tokens" => 5, "output_tokens" => nil},
        cost_usd: nil,
        saving_usd: nil,
        unpriced: false
      })

      assert series("ixway_tokens_total", model: "m", backend: "b", kind: "output") == nil
    end
  end

  describe "exposition" do
    test "renders Prometheus text 0.0.4 with no EOF terminator" do
      Gateway.record(envelope([]))
      body = Exposition.render(:prometheus) |> IO.iodata_to_binary()

      assert body =~ "# HELP ixway_gateway_requests_total"
      assert body =~ "# TYPE ixway_gateway_requests_total counter"

      assert body =~
               ~s(ixway_gateway_requests_total{backend="anthropic",egress_path="passthrough",ingress_dialect="anthropic",status="ok"} 1)

      refute body =~ "# EOF"
      refute body =~ "# UNIT"
    end

    test "renders OpenMetrics with the counter family unsuffixed, units, and EOF" do
      Gateway.record(envelope([]))
      body = Exposition.render(:openmetrics) |> IO.iodata_to_binary()

      # The classic OpenMetrics trap: the family drops `_total`, the sample
      # keeps it. A strict scraper rejects the whole document otherwise.
      assert body =~ "# TYPE ixway_gateway_requests counter"
      refute body =~ "# TYPE ixway_gateway_requests_total counter"
      assert body =~ "ixway_gateway_requests_total{backend=\"anthropic\""
      assert body =~ "# UNIT ixway_gateway_added_ttft_seconds seconds"
      assert String.ends_with?(body, "# EOF\n")
    end

    test "only renders compatible OpenMetrics units when every family is populated" do
      definitions = Metrics.definitions()

      for {name, definition} <- definitions do
        labels = Enum.map(definition.labels, &{&1, "fixture"})

        case definition.type do
          :counter -> Metrics.inc(name, labels)
          :gauge -> Metrics.set(name, labels, 1)
          :histogram -> Metrics.observe(name, labels, 1)
        end
      end

      body = Exposition.render(:openmetrics) |> IO.iodata_to_binary()

      assert length(Regex.scan(~r/^# TYPE /m, body)) == map_size(definitions)
      assert body =~ "# TYPE ixway_gateway_relay_seconds_per_chunk histogram"
      assert body =~ "ixway_gateway_relay_seconds_per_chunk_count"
      refute body =~ "# UNIT ixway_gateway_relay_seconds_per_chunk "

      for [_, family, unit] <- Regex.scan(~r/^# UNIT (\S+) (\S+)$/m, body) do
        assert String.ends_with?(family, "_" <> unit)
      end

      assert body =~ "# UNIT ixway_gateway_relay_seconds seconds"
    end

    test "renders a histogram as cumulative buckets plus sum and count" do
      Gateway.record(envelope([]))
      body = Exposition.render(:prometheus) |> IO.iodata_to_binary()

      assert body =~
               ~s(ixway_gateway_added_ttft_seconds_bucket{egress_path="passthrough",le="0.001"} 0)

      assert body =~
               ~s(ixway_gateway_added_ttft_seconds_bucket{egress_path="passthrough",le="0.0025"} 1)

      assert body =~
               ~s(ixway_gateway_added_ttft_seconds_bucket{egress_path="passthrough",le="+Inf"} 1)

      assert body =~ ~s(ixway_gateway_added_ttft_seconds_sum{egress_path="passthrough"} 0.002)
      assert body =~ ~s(ixway_gateway_added_ttft_seconds_count{egress_path="passthrough"} 1)
    end

    test "is byte-stable across renders of an unchanged registry" do
      Gateway.record(envelope([]))
      Ledger.record_row(%{resolved_model: "m", backend_id: "b", usage: %{"input_tokens" => 1}})

      first = Exposition.render(:prometheus) |> IO.iodata_to_binary()
      second = Exposition.render(:prometheus) |> IO.iodata_to_binary()

      assert first == second
    end

    test "escapes label values and help text rather than emitting a broken scrape" do
      Metrics.inc("ixway_gateway_diverted_total", backend: ~s(we"ird\\one))
      body = Exposition.render(:prometheus) |> IO.iodata_to_binary()

      assert body =~ ~s(backend="we\\"ird\\\\one")
    end

    test "negotiates on the raw Accept header a scraper actually sends" do
      prometheus_accept =
        "application/openmetrics-text;version=1.0.0,text/plain;version=0.0.4;q=0.5,*/*;q=0.1"

      assert Exposition.negotiate(prometheus_accept) == :openmetrics
      assert Exposition.negotiate("text/plain;version=0.0.4;q=0.5,*/*;q=0.1") == :prometheus
      assert Exposition.negotiate(nil) == :prometheus
    end
  end
end
