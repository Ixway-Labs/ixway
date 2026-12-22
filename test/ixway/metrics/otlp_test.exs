defmodule Ixway.Metrics.OTLPTest do
  # Shares the metrics registry and the application env switch.
  use ExUnit.Case, async: false

  alias Ixway.Metrics
  alias Ixway.Metrics.{Gateway, OTLP}
  alias Ixway.Observe.Envelope

  @start_nano 1_754_400_000_000_000_000

  setup do
    Metrics.reset()
    on_exit(fn -> Application.delete_env(:ixway, Metrics) end)
    :ok
  end

  defp record_one do
    Gateway.record(%Envelope{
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
    })
  end

  defp metric(payload, name) do
    payload
    |> get_in(["resourceMetrics", Access.at(0), "scopeMetrics", Access.at(0), "metrics"])
    |> Enum.find(&(&1["name"] == name))
  end

  describe "the payload" do
    test "carries resource and scope identity" do
      Application.put_env(:ixway, Metrics, otlp: [service_name: "ixway-edge"])

      resource =
        OTLP.payload(@start_nano) |> get_in(["resourceMetrics", Access.at(0), "resource"])

      assert %{"key" => "service.name", "value" => %{"stringValue" => "ixway-edge"}} in resource[
               "attributes"
             ]
    end

    test "encodes a counter as a cumulative monotonic sum with an int64 string" do
      record_one()
      sum = metric(OTLP.payload(@start_nano), "ixway_gateway_requests_total")["sum"]

      # 2 = CUMULATIVE. Exporting DELTA here would double-count on every
      # collector that re-aggregates, and nothing rejects the mistake.
      assert sum["aggregationTemporality"] == 2
      assert sum["isMonotonic"] == true
      assert [%{"asInt" => "1", "startTimeUnixNano" => start}] = sum["dataPoints"]
      assert start == to_string(@start_nano)
    end

    test "encodes a scaled counter as a double, not a truncated int" do
      Metrics.add_micro("ixway_spend_usd_total", [model: "m", backend: "b"], 0.00125)
      point = metric(OTLP.payload(@start_nano), "ixway_spend_usd_total")["sum"]["dataPoints"]

      assert [%{"asDouble" => 0.00125}] = point
      assert metric(OTLP.payload(@start_nano), "ixway_spend_usd_total")["unit"] == "{USD}"
    end

    test "de-cumulates histogram buckets, which the registry holds cumulative" do
      for value <- [0.000_01, 0.000_2, 0.002, 5.0] do
        Metrics.observe("ixway_gateway_added_ttft_seconds", [egress_path: "passthrough"], value)
      end

      point =
        OTLP.payload(@start_nano)
        |> metric("ixway_gateway_added_ttft_seconds")
        |> get_in(["histogram", "dataPoints", Access.at(0)])

      counts = Enum.map(point["bucketCounts"], &String.to_integer/1)

      # Per-bucket, not running totals — and one longer than the bounds, the
      # extra entry being the overflow past the last bound (the 5.0s draw).
      assert length(counts) == length(point["explicitBounds"]) + 1
      assert Enum.sum(counts) == 4
      assert List.last(counts) == 1
      assert point["count"] == "4"
      assert_in_delta point["sum"], 5.00221, 0.00001
    end

    test "maps gen-ai semantic-convention attribute keys where they fit" do
      Metrics.inc("ixway_tokens_total",
        model: "claude-haiku-4-5",
        backend: "anthropic",
        kind: "input"
      )

      attributes =
        OTLP.payload(@start_nano)
        |> metric("ixway_tokens_total")
        |> get_in(["sum", "dataPoints", Access.at(0), "attributes"])

      keyed = Map.new(attributes, &{&1["key"], &1["value"]["stringValue"]})

      assert keyed["gen_ai.request.model"] == "claude-haiku-4-5"
      assert keyed["gen_ai.token.type"] == "input"
      # No convention fits a gateway's own backend id, so it stays namespaced
      # rather than being forced into `gen_ai.system`, which means something
      # else.
      assert keyed["ixway.backend"] == "anthropic"
    end

    test "uses UCUM units" do
      record_one()
      payload = OTLP.payload(@start_nano)

      assert metric(payload, "ixway_gateway_added_ttft_seconds")["unit"] == "s"
      assert metric(payload, "ixway_gateway_relay_seconds_per_chunk")["unit"] == "s"
      assert metric(payload, "ixway_gateway_requests_total")["unit"] == "1"
    end
  end

  describe "export" do
    setup do
      test = self()

      collector =
        start_supervised!(
          {Bandit,
           plug:
             {Ixway.Metrics.OTLPTest.Collector,
              %{notify: test, status: Process.get(:collector_status, 200)}},
           scheme: :http,
           ip: :loopback,
           port: 0},
          id: make_ref()
        )

      {:ok, {_address, port}} = ThousandIsland.listener_info(collector)
      {:ok, endpoint: "http://127.0.0.1:#{port}"}
    end

    test "posts OTLP JSON to /v1/metrics and counts the success", %{endpoint: endpoint} do
      Application.put_env(:ixway, Metrics, otlp: [endpoint: endpoint])
      record_one()

      assert {:ok, 200} = OTLP.export_now()
      assert_receive {:otlp, request}, 1_000

      assert request.path == "/v1/metrics"
      assert {"content-type", "application/json"} in request.headers
      assert Enum.any?(request.body["resourceMetrics"])

      assert Enum.find(Metrics.snapshot(), &(&1.name == "ixway_metrics_otlp_exports_total")).value ==
               1
    end

    test "sends configured headers", %{endpoint: endpoint} do
      Application.put_env(:ixway, Metrics,
        otlp: [endpoint: endpoint, headers: [{"x-scope-orgid", "acme"}]]
      )

      assert {:ok, 200} = OTLP.export_now()
      assert_receive {:otlp, request}, 1_000
      assert {"x-scope-orgid", "acme"} in request.headers
    end

    test "an unreachable collector is an error, counted, never a crash" do
      Application.put_env(:ixway, Metrics,
        otlp: [endpoint: "http://127.0.0.1:1", timeout_ms: 500]
      )

      assert {:error, _reason} = OTLP.export_now()

      series = Enum.find(Metrics.snapshot(), &(&1.name == "ixway_metrics_otlp_exports_total"))
      assert series.labels == [outcome: "error"]
      assert Process.alive?(Process.whereis(OTLP))
    end

    test "with no endpoint configured the exporter idles" do
      assert {:error, :not_configured} = OTLP.export_now()

      assert Enum.find(Metrics.snapshot(), &(&1.name == "ixway_metrics_otlp_exports_total")) ==
               nil
    end
  end

  defmodule Collector do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, %{notify: notify} = config) do
      {:ok, body, conn} = read_body(conn, length: 50_000_000)

      send(
        notify,
        {:otlp, %{path: conn.request_path, headers: conn.req_headers, body: Jason.decode!(body)}}
      )

      send_resp(conn, config.status, "{}")
    end
  end
end
