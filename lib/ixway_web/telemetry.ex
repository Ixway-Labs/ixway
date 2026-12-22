defmodule IxwayWeb.Telemetry do
  @moduledoc """
  Phoenix, Ecto and VM metrics plus node-local Ixway dashboard samples.

  Development charts sample the existing in-memory metrics registry every
  ten seconds. Counters and latency means are since this node booted, rather
  than request rates or percentiles. Empty latency populations emit no point.
  Sampling performs no database query and adds no request-path events.
  """
  use Supervisor
  import Telemetry.Metrics

  @doc "Starts metric sampling and the optional development history process."
  @spec start_link(arg :: term()) :: Supervisor.on_start()
  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    history =
      if Application.get_env(:ixway, :dev_routes, false),
        do: [{IxwayWeb.MetricsHistory, metrics: metrics()}],
        else: []

    children =
      history ++
        [
          # Telemetry poller will execute the given period measurements
          # every 10_000ms. Learn more here: https://telemetry-metrics.hexdocs.pm
          {:telemetry_poller, measurements: periodic_measurements(), period: 10_000}
          # Add reporters as children of your supervision tree.
          # {Telemetry.Metrics.ConsoleReporter, metrics: metrics()}
        ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc "Lists the Phoenix, database, VM and gateway metrics presented by the dashboard."
  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    [
      # Phoenix Metrics
      summary("phoenix.endpoint.start.system_time",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.start.system_time",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.exception.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.socket_connected.duration",
        unit: {:native, :millisecond}
      ),
      sum("phoenix.socket_drain.count"),
      summary("phoenix.channel_joined.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.channel_handled_in.duration",
        tags: [:event],
        unit: {:native, :millisecond}
      ),

      # Database Metrics
      summary("ixway.repo.query.total_time",
        unit: {:native, :millisecond},
        description: "The sum of the other measurements"
      ),
      summary("ixway.repo.query.decode_time",
        unit: {:native, :millisecond},
        description: "The time spent decoding the data received from the database"
      ),
      summary("ixway.repo.query.query_time",
        unit: {:native, :millisecond},
        description: "The time spent executing the query"
      ),
      summary("ixway.repo.query.queue_time",
        unit: {:native, :millisecond},
        description: "The time spent waiting for a database connection"
      ),
      summary("ixway.repo.query.idle_time",
        unit: {:native, :millisecond},
        description:
          "The time the connection spent waiting before being checked out for the query"
      ),

      # VM Metrics
      summary("vm.memory.total", unit: {:byte, :kilobyte}),
      summary("vm.total_run_queue_lengths.total"),
      summary("vm.total_run_queue_lengths.cpu"),
      summary("vm.total_run_queue_lengths.io")
    ] ++ dashboard_metrics()
  end

  defp periodic_measurements do
    if Application.get_env(:ixway, :dev_routes, false),
      do: [{__MODULE__, :poll_metrics, []}],
      else: []
  end

  @sample [:ixway, :dashboard, :sample]

  defp dashboard_metrics do
    for {name, description, unit} <- [
          {:requests, "Settled requests since node boot", :unit},
          {:streams, "Settled streaming requests since node boot", :unit},
          {:shed, "Shed requests since node boot", :unit},
          {:refusals, "Refused requests since node boot", :unit},
          {:added_ttft, "Mean added TTFT since node boot, including client body reading",
           :millisecond},
          {:upstream_ttft, "Mean upstream TTFT since node boot", :millisecond},
          {:relay, "Mean per-chunk relay since node boot, including client backpressure",
           :millisecond},
          {:ledger_rows, "Ledger rows written since node boot", :unit},
          {:input_tokens, "Input tokens recorded since node boot", :unit},
          {:output_tokens, "Output tokens recorded since node boot", :unit},
          {:priced_spend, "Priced spend in USD since node boot; excludes unpriced requests",
           :unit},
          {:unpriced, "Unpriced requests recorded since node boot", :unit}
        ] do
      last_value("ixway.#{name}",
        event_name: @sample,
        measurement: name,
        unit: unit,
        description: description,
        reporter_options: [nav: "ixway"]
      )
    end
  end

  @doc "Samples this node's gateway and ledger counters without database access."
  @spec poll_metrics() :: :ok
  def poll_metrics do
    series = Enum.group_by(Ixway.Metrics.snapshot(), & &1.name)

    measurements =
      %{
        requests: total(series, "ixway_gateway_requests_total"),
        streams: total(series, "ixway_gateway_streams_total"),
        shed: total(series, "ixway_gateway_shed_total"),
        refusals: total(series, "ixway_gateway_refusals_total"),
        added_ttft: mean_ms(series, "ixway_gateway_added_ttft_seconds"),
        upstream_ttft: mean_ms(series, "ixway_gateway_upstream_ttft_seconds"),
        relay:
          ratio_ms(
            total(series, "ixway_gateway_relay_seconds_total"),
            total(series, "ixway_gateway_relay_chunks_total")
          ),
        ledger_rows: total(series, "ixway_ledger_rows_total"),
        input_tokens: tokens(series, "input"),
        output_tokens: tokens(series, "output"),
        priced_spend: total(series, "ixway_spend_usd_total"),
        unpriced: total(series, "ixway_unpriced_requests_total")
      }
      |> Map.reject(fn {_name, value} -> is_nil(value) end)

    :telemetry.execute(@sample, measurements, %{})
  end

  defp total(series, name), do: series |> Map.get(name, []) |> Enum.reduce(0, &(&1.value + &2))

  defp tokens(series, kind) do
    series
    |> Map.get("ixway_tokens_total", [])
    |> Enum.filter(&(Keyword.get(&1.labels, :kind) == kind))
    |> Enum.reduce(0, &(&1.value + &2))
  end

  defp mean_ms(series, name) do
    {sum, count} =
      series
      |> Map.get(name, [])
      |> Enum.reduce({0, 0}, fn metric, {sum, count} ->
        {sum + metric.sum, count + metric.count}
      end)

    ratio_ms(sum, count)
  end

  defp ratio_ms(_sum, 0), do: nil
  defp ratio_ms(sum, count), do: sum / count * 1_000
end
