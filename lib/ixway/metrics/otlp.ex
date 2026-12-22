defmodule Ixway.Metrics.OTLP do
  @moduledoc """
  Periodic OTLP/HTTP export of the metrics registry, as JSON, over `Req`.

  ## Why hand-written, and not the OpenTelemetry SDK

  The same reasoning as for the hand-written OpenMetrics renderer. What is
  needed here is one serializer for a registry we already own and one HTTP
  POST on a timer — the `opentelemetry` + `opentelemetry_exporter` pair
  brings a metrics SDK, its own instrument registry, and a protobuf toolchain
  to replace machinery that exists ten lines away. OTLP/JSON is a stable,
  specified encoding of the same protobuf schema, and `Req` is already a
  dependency. If tracing lands later — spans, context propagation,
  `session.id` — that is a real SDK job and this decision does not bind it.

  ## Semantic conventions, where they actually fit

  Data-point attributes use gen-ai semantic-convention keys where the mapping
  is exact (`model` → `gen_ai.request.model`, `kind` → `gen_ai.token.type`,
  whose `input`/`output` values are the convention's own) and `ixway.`-
  prefixed keys everywhere else.

  Instrument *names* stay ours, deliberately. The convention's
  `gen_ai.client.token.usage` is a **histogram of tokens per request**; we
  hold a cumulative counter. Publishing a counter under that name would be
  undetectably wrong at the collector, and the point of this stage is to be
  the vendor whose numbers survive being read closely.

  ## Temporality

  Everything is exported CUMULATIVE with a `startTimeUnixNano` fixed at boot,
  which is what the underlying counters actually are. A restart resets them,
  and a collector reads that as a counter reset — the same semantics
  Prometheus already has for the same scrape.

  Configure with:

      config :ixway, Ixway.Metrics,
        otlp: [
          endpoint: "http://collector:4318",
          headers: [{"x-api-key", "..."}],
          interval_ms: 15_000,
          service_name: "ixway"
        ]

  With no `:endpoint` the exporter idles — it stays in the supervision tree
  so runtime configuration works without a code change.
  """

  use GenServer

  require Logger

  alias Ixway.Metrics
  alias Ixway.Operator.{CredentialDestination, Secrets, Settings, SettingsCache}
  alias Ixway.Outbound

  @default_interval_ms 15_000
  # Timers are rescheduled from `handle_info`, never `:timer.send_interval/2`,
  # so a slow collector cannot queue exports behind each other.
  @jitter 0.1

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(Ixway.PubSub, SettingsCache.topic())
    {:ok, schedule(%{start_nano: System.system_time(:nanosecond), timer: nil})}
  end

  @doc """
  Exports once, synchronously, and returns the outcome.

  For `mix ixway.metrics.export --once` and for tests: an exporter whose only
  trigger is a timer cannot be verified against a real collector without
  waiting out an interval, and "run it once and tell me what happened" is
  what an operator wiring up a collector actually needs.
  """
  @spec export_now() :: {:ok, pos_integer()} | {:error, term()}
  def export_now, do: GenServer.call(__MODULE__, :export, 30_000)

  @impl true
  def handle_call(:export, _from, state), do: {:reply, do_export(state), state}

  @impl true
  def handle_info(:export, state) do
    do_export(state)
    {:noreply, schedule(%{state | timer: nil})}
  end

  def handle_info({SettingsCache, _origin, {:changed, "metrics." <> _rest}}, state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    {:noreply, schedule(%{state | timer: nil})}
  end

  def handle_info({SettingsCache, _origin, {:changed, _other_key}}, state),
    do: {:noreply, state}

  @doc """
  The OTLP `ResourceMetrics` payload for the current registry.

  Public because the encoding is the part worth asserting: a golden test over
  this map catches a wrong aggregation temporality or a re-cumulated bucket
  list, and a live collector will happily accept both.
  """
  @spec payload(integer()) :: map()
  def payload(start_nano) do
    now = System.system_time(:nanosecond)

    metrics =
      Metrics.snapshot()
      |> Enum.chunk_by(& &1.name)
      |> Enum.map(&metric(&1, start_nano, now))

    %{
      "resourceMetrics" => [
        %{
          "resource" => %{"attributes" => resource_attributes()},
          "scopeMetrics" => [
            %{
              "scope" => %{"name" => "ixway", "version" => version()},
              "metrics" => metrics
            }
          ]
        }
      ]
    }
  end

  ## Encoding

  defp metric([first | _rest] = series, start_nano, now) do
    base = %{"name" => first.name, "description" => first.help, "unit" => unit(first)}
    points = Enum.map(series, &data_point(&1, start_nano, now))

    case first.type do
      :counter ->
        Map.put(base, "sum", %{
          "dataPoints" => points,
          # 2 = AGGREGATION_TEMPORALITY_CUMULATIVE
          "aggregationTemporality" => 2,
          "isMonotonic" => true
        })

      :gauge ->
        Map.put(base, "gauge", %{"dataPoints" => points})

      :histogram ->
        Map.put(base, "histogram", %{"dataPoints" => points, "aggregationTemporality" => 2})
    end
  end

  defp data_point(%{type: :histogram} = series, start_nano, now) do
    {bounds, cumulative} = Enum.unzip(series.buckets)

    %{
      "attributes" => attributes(series.labels),
      "startTimeUnixNano" => to_string(start_nano),
      "timeUnixNano" => to_string(now),
      "count" => to_string(series.count),
      "sum" => series.sum,
      "explicitBounds" => bounds,
      "bucketCounts" => Enum.map(decumulate(cumulative, series.count), &to_string/1)
    }
  end

  defp data_point(series, start_nano, now) do
    point = %{
      "attributes" => attributes(series.labels),
      "startTimeUnixNano" => to_string(start_nano),
      "timeUnixNano" => to_string(now)
    }

    # int64 travels as a string in proto3 JSON; a double travels as a number.
    case series.value do
      value when is_integer(value) -> Map.put(point, "asInt", to_string(value))
      value -> Map.put(point, "asDouble", value)
    end
  end

  # OTLP `bucketCounts` are per-bucket and one longer than `explicitBounds`
  # — the trailing entry is the overflow above the last bound. The registry
  # holds them cumulative for Prometheus, which wants exactly the opposite,
  # and a collector cannot tell a re-cumulated list from a real one: every
  # bucket simply looks busier than it was.
  defp decumulate(cumulative, total) do
    {per_bucket, last} =
      Enum.map_reduce(cumulative, 0, fn running, previous -> {running - previous, running} end)

    per_bucket ++ [total - last]
  end

  @attribute_keys %{
    model: "gen_ai.request.model",
    kind: "gen_ai.token.type"
  }

  defp attributes(labels) do
    for {key, value} <- labels do
      %{
        "key" => Map.get(@attribute_keys, key, "ixway.#{key}"),
        "value" => %{"stringValue" => to_string(value)}
      }
    end
  end

  defp resource_attributes do
    [
      %{"key" => "service.name", "value" => %{"stringValue" => service_name()}},
      %{"key" => "service.version", "value" => %{"stringValue" => version()}},
      %{"key" => "service.instance.id", "value" => %{"stringValue" => to_string(node())}}
    ]
  end

  # OTLP units are UCUM. "1" is the unitless count, which is what a request
  # or token counter is.
  defp unit(%{unit: "seconds"}), do: "s"
  defp unit(%{unit: "usd"}), do: "{USD}"
  defp unit(_series), do: "1"

  ## Transport

  defp do_export(state) do
    case endpoint() do
      nil ->
        {:error, :not_configured}

      endpoint ->
        post(endpoint, payload(state.start_nano))
    end
  end

  defp post(endpoint, payload) do
    url = String.trim_trailing(endpoint, "/") <> "/v1/metrics"
    {headers, vault?} = headers()

    # Only a stored secret is held to https; headers the deployment configured
    # keep going to the collector it named.
    if CredentialDestination.insecure?(url, vault?) do
      report(:credential_over_plain_http)
    else
      send_request(url, payload, headers)
    end
  end

  defp send_request(url, payload, headers) do
    result =
      Outbound.status_options()
      |> Keyword.merge(
        url: url,
        json: payload,
        headers: headers,
        retry: false,
        receive_timeout: config(:timeout_ms, 10_000)
      )
      |> Req.post()

    case result do
      {:ok, %{status: status}} when status in 200..299 ->
        Metrics.inc("ixway_metrics_otlp_exports_total", outcome: "ok")
        {:ok, status}

      {:ok, %{status: status}} ->
        report({:status, status})

      {:error, exception} ->
        report(exception)
    end
  end

  # Loud once per failure but never noisier than the export interval, and
  # counted so the failure is visible on the surface it is failing to
  # populate — an exporter that dies quietly is worse than one that never ran.
  defp report(reason) do
    Metrics.inc("ixway_metrics_otlp_exports_total", outcome: "error")
    Logger.warning("ixway: OTLP metrics export failed: #{inspect(reason)}")
    {:error, reason}
  end

  defp schedule(state) do
    if configured?() do
      interval = config(:interval_ms, @default_interval_ms)
      spread = round(interval * @jitter)
      delay = interval - spread + :rand.uniform(2 * spread + 1) - 1
      %{state | timer: Process.send_after(self(), :export, delay)}
    else
      state
    end
  end

  defp configured?, do: endpoint() != nil

  defp endpoint do
    case config(:endpoint, nil) do
      url when is_binary(url) and url != "" -> url
      _absent -> nil
    end
  end

  defp headers do
    configured = config(:headers, [])

    case Settings.value!("metrics.otlp_bearer_secret") do
      name when is_binary(name) and name != "" ->
        case Secrets.fetch_destination(name, "export") do
          {:ok, value} ->
            {List.keystore(configured, "authorization", 0, {"authorization", "Bearer " <> value}),
             true}

          :error ->
            Logger.warning(
              "ixway: metrics.otlp_bearer_secret #{name} is not a stored export credential; " <>
                "no authorization is sent"
            )

            {configured, false}
        end

      _unset ->
        {configured, false}
    end
  end

  defp service_name, do: config(:service_name, "ixway")

  defp config(:endpoint, _default), do: Settings.value!("metrics.otlp_endpoint")
  defp config(:service_name, _default), do: Settings.value!("metrics.otlp_service_name")
  defp config(:interval_ms, _default), do: Settings.value!("metrics.otlp_interval_ms")
  defp config(:timeout_ms, _default), do: Settings.value!("metrics.otlp_timeout_ms")

  defp config(key, default) do
    :ixway
    |> Application.get_env(Ixway.Metrics, [])
    |> Keyword.get(:otlp, [])
    |> Keyword.get(key, default)
  end

  defp version do
    case :application.get_key(:ixway, :vsn) do
      {:ok, vsn} -> to_string(vsn)
      :undefined -> "unknown"
    end
  end
end
