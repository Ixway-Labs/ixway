defmodule Ixway.Metrics.Exposition do
  @moduledoc """
  Renders the registry as Prometheus text exposition 0.0.4 or OpenMetrics
  1.0.0, hand-written — no `nimble_parsec`, no exposition
  library, ~150 lines against a dependency and its compile cost.

  The two formats differ in exactly two places, which is why one renderer
  parameterized by a flag beats two renderers that drift:

  1. **Counter family naming.** Prometheus declares `# TYPE foo_total
     counter`; OpenMetrics declares `# TYPE foo counter` and *samples* it as
     `foo_total`. Getting this backwards is the classic OpenMetrics bug — a
     scraper that strictly validates rejects the whole scrape.
  2. **`# EOF`.** OpenMetrics requires the terminator; Prometheus 0.0.4 has
     none, and a stray `# EOF` is a parse error there.

  OpenMetrics also carries `# UNIT`, which Prometheus text has no notion of.

  Content negotiation is on the raw `Accept` header rather than Phoenix
  format negotiation: Prometheus sends
  `application/openmetrics-text;version=1.0.0,text/plain;version=0.0.4;q=0.5,*/*;q=0.1`,
  which no `:accepts` plug is going to resolve the way a scraper means it.

  Output is sorted by name then labels, so a scrape is byte-stable given the
  same registry — which is what makes the golden test in
  `Ixway.MetricsExpositionTest` an equality assertion rather than a
  collection of `=~`.
  """

  alias Ixway.Gateway.{InFlight, Registry}
  alias Ixway.Metrics

  @prometheus "text/plain; version=0.0.4; charset=utf-8"
  @openmetrics "application/openmetrics-text; version=1.0.0; charset=utf-8"

  @doc """
  Picks a format from an `Accept` header value.

  Defaults to Prometheus: it is the format every scraper accepts, and
  answering OpenMetrics to a client that did not ask is how a strict parser
  gets a `# EOF` it cannot read.
  """
  @spec negotiate(String.t() | nil) :: :prometheus | :openmetrics
  def negotiate(accept) when is_binary(accept) do
    if String.contains?(accept, "application/openmetrics-text"),
      do: :openmetrics,
      else: :prometheus
  end

  def negotiate(_accept), do: :prometheus

  @doc "The `Content-Type` for a format."
  @spec content_type(:prometheus | :openmetrics) :: String.t()
  def content_type(:openmetrics), do: @openmetrics
  def content_type(:prometheus), do: @prometheus

  @doc """
  Renders the current registry.

  Gauges that are read rather than accumulated — in-flight depth — are
  refreshed here, at scrape time, from ETS. A scrape is not the request
  path, so it may read state, but it must not become a Postgres amplifier,
  so it reads only what is already in memory.
  """
  @spec render(:prometheus | :openmetrics) :: iodata()
  def render(format \\ :prometheus) do
    refresh_gauges()

    body =
      Metrics.snapshot()
      |> Enum.chunk_by(& &1.name)
      |> Enum.map(&family(&1, format))

    case format do
      :openmetrics -> [body, "# EOF\n"]
      :prometheus -> body
    end
  end

  defp refresh_gauges do
    for backend <- Registry.backends() do
      Metrics.set("ixway_gateway_inflight", [backend: backend.id], InFlight.depth(backend.id))
    end
  rescue
    # The registry is not warm (boot, or a unit test with no gateway). A
    # scrape that omits a gauge beats a scrape that 500s.
    _exception -> :ok
  end

  defp family([first | _rest] = series, format) do
    [
      "# HELP ",
      family_name(first, format),
      " ",
      escape_help(first.help),
      "\n",
      "# TYPE ",
      family_name(first, format),
      " ",
      to_string(first.type),
      "\n",
      unit_line(first, format),
      Enum.map(series, &samples(&1, format))
    ]
  end

  # In OpenMetrics a counter's *family* name drops the `_total` its samples
  # carry; in Prometheus text the family is named exactly as the sample.
  defp family_name(%{name: name, type: :counter}, :openmetrics),
    do: String.replace_suffix(name, "_total", "")

  defp family_name(%{name: name}, _format), do: name

  defp unit_line(%{unit: unit} = series, :openmetrics) when is_binary(unit) do
    name = family_name(series, :openmetrics)

    # Keep legacy names and their registry units. Strict OpenMetrics scrapers
    # reject the entire document when a UNIT does not suffix the family name.
    if String.ends_with?(name, "_" <> unit), do: ["# UNIT ", name, " ", unit, "\n"], else: []
  end

  defp unit_line(_series, _format), do: []

  defp samples(%{type: :histogram} = series, _format) do
    labels = series.labels

    buckets =
      for {bound, count} <- series.buckets do
        [
          series.name,
          "_bucket",
          labels(labels, le: format_number(bound)),
          " ",
          to_string(count),
          "\n"
        ]
      end

    [
      buckets,
      [series.name, "_bucket", labels(labels, le: "+Inf"), " ", to_string(series.count), "\n"],
      [series.name, "_sum", labels(labels), " ", format_number(series.sum), "\n"],
      [series.name, "_count", labels(labels), " ", to_string(series.count), "\n"]
    ]
  end

  defp samples(series, _format) do
    [series.name, labels(series.labels), " ", format_number(series.value), "\n"]
  end

  defp labels(labels, extra \\ [])
  defp labels([], []), do: []

  defp labels(labels, extra) do
    rendered =
      Enum.map_join(labels ++ extra, ",", fn {key, value} ->
        [to_string(key), "=\"", escape_label(to_string(value)), "\""]
      end)

    ["{", rendered, "}"]
  end

  # Integers render without a decimal point so a counter reads as a counter;
  # floats keep enough precision for microsecond bucket bounds, which
  # `Float.to_string/1`'s shortest-round-trip form gives without the
  # scientific notation `:erlang.float_to_binary/1` would produce for 2e-6.
  defp format_number(value) when is_integer(value), do: Integer.to_string(value)

  defp format_number(value) when is_float(value) do
    if value == Float.round(value) and abs(value) < 1.0e15 do
      value |> trunc() |> Integer.to_string()
    else
      :erlang.float_to_binary(value, [:short])
    end
  end

  defp escape_help(help) do
    help |> String.replace("\\", "\\\\") |> String.replace("\n", "\\n")
  end

  defp escape_label(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
    |> String.replace("\n", "\\n")
  end
end
