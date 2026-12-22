defmodule IxwayWeb.Gateway.PerformancePanel do
  @moduledoc """
  Performance on the Gateway overview: how much latency the gateway adds, and where
  requests fail (ADR-0212).

  The numbers come from `Ixway.Observe.Performance`, which aggregates the
  per-request timings already on the ledger in SQL and returns no rows. It
  is capped at seven days: no rollup holds these timings, so the window is the
  Gateway presets (`1h`, `24h`, `7d`, `7d` by default) or a custom range, never
  longer than seven days, and read in a `start_async` task with skeletons
  until it lands. `/metrics` stays the operator's instrument for
  anything finer.

  "Added TTFT" is what the gateway did before the upstream call, including
  reading the client's request body, so a slow upload inflates it (the same
  caveat as `ixway_gateway_added_ttft_seconds`). A backend's health word
  (`status/1`, drawn by `status_badge kind={:backend_health}`) is derived from
  its error rate over the window and is a reading of this page's numbers, not
  a health check.
  """
  use IxwayWeb, :html

  import IxwayWeb.FilterComponents, only: [filter_bar: 1]

  alias Ixway.Query.Filter
  alias IxwayWeb.{Charts, DurationText, Filters, ScopeLine, TimeText}

  @max_hours 168
  @filter_opts [entity: :requests, default_window: :week]
  @presets_hours %{hour: 1, day: 24, week: 168}

  # An error rate at or above these reads as degraded or failing. Display
  # thresholds, not an SLO.
  @degraded_rate 0.02
  @failing_rate 0.10

  @doc "The picker's codec options: the window is the only dimension."
  @spec filter_opts() :: keyword()
  def filter_opts, do: @filter_opts

  @doc """
  The page's window, read from its URL. `window=24h` and `window=7d` came
  before the shared picker and still open; every window the picker writes does
  too.
  """
  @spec filter(params :: map()) :: Filter.t()
  def filter(params) when is_map(params) do
    params
    |> Map.take(~w(window from to))
    |> Map.update("window", nil, &legacy_window/1)
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> Filters.parse([:window], @filter_opts)
  end

  defp legacy_window("24h"), do: "day"
  defp legacy_window("7d"), do: "week"
  defp legacy_window(other), do: other

  @doc """
  What to ask `Ixway.Observe.Performance.report/1` for: the hours it ends at
  `:now` back from. The report holds seven days at most, so a longer window
  reads its last seven days and the scope line says so.
  """
  @spec request(filter :: Filter.t(), now :: DateTime.t()) :: [
          hours: pos_integer(),
          now: DateTime.t()
        ]
  def request(%Filter{} = filter, %DateTime{} = now) do
    {from, to} = Filter.time_bounds(filter, now)
    to = to || now
    hours = if from, do: ceil(DateTime.diff(to, from, :second) / 3600), else: @max_hours
    [hours: hours |> max(1) |> min(@max_hours), now: to]
  end

  @doc """
  A backend's health over the window, from its error rate alone: the
  `IxwayWeb.StatusVocabulary` `:backend_health` value `status_badge/1` paints.
  """
  @spec status(error_rate :: float() | nil) :: String.t()
  def status(nil), do: "no_traffic"
  def status(rate) when rate >= @failing_rate, do: "failing"
  def status(rate) when rate >= @degraded_rate, do: "degraded"
  def status(_rate), do: "healthy"

  defp error_detail(nil), do: nil
  defp error_detail(rate), do: percent(rate) <> " errors"

  defp upstream_rows(backends),
    do: Enum.map(backends, &%{label: &1.backend_id, value: &1.upstream_p50})

  defp ms(value), do: DurationText.format(value)

  defp bucket_label(%DateTime{} = at, :hour), do: TimeText.display(at, :short)
  defp bucket_label(%DateTime{} = at, :day), do: TimeText.display(at, :date)

  defp scope_line(nil, filter), do: ScopeLine.read(filter, {nil, "request"}, nil)

  defp scope_line(report, filter) do
    ScopeLine.read(span(report, filter), {report.summary.requests, "request"}, report.to)
  end

  # The window the report actually covers: a Gateway preset when the
  # relative window it read is one, otherwise the range it read.
  defp span(report, %Filter{time_range: %{window: window}} = filter) when not is_nil(window) do
    case Enum.find(@presets_hours, fn {_preset, hours} -> hours == report.hours end) do
      {preset, _hours} -> %Filter{filter | time_range: %{window: preset, from: nil, to: nil}}
      nil -> range(filter, report)
    end
  end

  defp span(report, %Filter{} = filter), do: range(filter, report)

  defp range(%Filter{} = filter, report),
    do: %Filter{filter | time_range: %{window: nil, from: report.from, to: report.to}}

  defp line_series(report) do
    [
      %{
        key: "p50",
        points: Enum.map(report.series, &{DateTime.to_iso8601(&1.at), &1.added_p50})
      },
      %{
        key: "p95",
        points: Enum.map(report.series, &{DateTime.to_iso8601(&1.at), &1.added_p95})
      }
    ]
  end

  defp failure_series(report) do
    days = Enum.map(report.failures, &Date.to_iso8601(&1.day))

    series =
      for {key, field} <- [
            {"Errors", :errors},
            {"Failovers", :failovers},
            {"429s", :rate_limited}
          ] do
        %{
          key: key,
          points: Enum.map(report.failures, &{Date.to_iso8601(&1.day), Map.fetch!(&1, field)})
        }
      end

    {days, series}
  end

  attr :report, :map, default: nil
  attr :filter, Filter, required: true
  attr :loading, :boolean, default: false
  attr :failed, :boolean, default: false

  @spec summary(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def summary(assigns) do
    ~H"""
    <section id="performance" aria-labelledby="performance-heading" class="space-y-3">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div class="flex items-baseline gap-2">
          <h2 id="performance-heading" class="font-semibold">Performance</h2>
          <span id="performance-scope" class="page-scope text-xs tabular-nums text-muted">
            {scope_line(@report, @filter)}
          </span>
        </div>
      </div>
      <.filter_bar
        id="performance-filters"
        prefix="performance"
        dims={[:window]}
        opts={filter_opts()}
        filter={@filter}
        presets={Filters.gateway_presets()}
        event="performance_window"
        clear_event="performance_window_clear"
      />

      <div :if={@failed} id="performance-failed" class="alert alert-warning" role="alert">
        The timings could not be read. {if @report, do: "Showing the last available window."}
      </div>

      <div
        :if={is_nil(@report) and !@failed}
        id="performance-skeleton"
        class="space-y-4"
        role="status"
      >
        <span class="sr-only">Loading performance…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel is-figure"></span>
        <span class="ix-skel"></span>
        <span class="ix-skel"></span>
      </div>

      <div :if={@report} id="performance-data" class="space-y-4" aria-busy={to_string(@loading)}>
        <div class="ix-stats">
          <%!-- drill: none — a percentile over the window, not a list of requests --%>
          <.stat
            id="performance-added-p50"
            label="Added TTFT p50"
            hint={"p95 " <> ms(@report.summary.added_p95)}
            icon="hero-clock"
            tone={:hero}
          >
            {DurationText.format(@report.summary.added_p50)}
            <:info label="About added TTFT">
              Time before the upstream call, including reading the client's request body. The hint
              is the 95th percentile.
            </:info>
          </.stat>
          <.stat
            id="performance-error-rate"
            label="Error rate"
            icon="hero-exclamation-triangle"
            href={
              ~p"/requests?#{%{gateway_failure: true, from: DateTime.to_iso8601(@report.from), to: DateTime.to_iso8601(@report.to)}}"
            }
          >
            {percent(@report.summary.error_rate)}
            <:info label="About error rate">
              Upstream and gateway errors, plus 429s, over all recorded requests in this window.
            </:info>
          </.stat>
          <%!-- drill: none — a count of requests whose routing tried more than one target --%>
          <.stat id="performance-failovers" label="Failovers" icon="hero-arrows-right-left">
            <.metric_number value={@report.summary.failovers} />
            <:info label="About failovers">
              A failover is a request for which the gateway tried another routing target after its first attempt. Each request counts once.
            </:info>
          </.stat>
        </div>

        <details id="performance-details" class="ix-group">
          <summary><span class="ix-group-title">Latency and failure details</span></summary>
          <div class="space-y-4 p-3">
            <div id="performance-health" class="flex flex-wrap items-center gap-x-6 gap-y-2 text-sm">
              <span :if={@report.backends == []} class="text-base-content/60">No backend traffic —</span>
              <span
                :for={b <- @report.backends}
                id={"performance-health-#{dom_id(b.backend_id)}"}
                class="inline-flex items-center gap-2"
              >
                <span class="font-mono">{b.backend_id}</span>
                <.status_badge
                  kind={:backend_health}
                  status={status(b.error_rate)}
                  detail={error_detail(b.error_rate)}
                />
                <span class="tabular-nums text-base-content/70">Added TTFT p50 {ms(b.added_p50)}</span>
              </span>
            </div>

            <.viz id="performance-added-viz" title={"Added TTFT by #{@report.bucket}"}>
              <:chart>
                <Charts.line
                  :if={@report.series != []}
                  id="performance-added-line"
                  series={line_series(@report)}
                  unit={:ms}
                  label="Added time to first byte, p50 and p95"
                />
                <p :if={@report.series == []} class="p-4 text-sm text-base-content/60">—</p>
              </:chart>
              <:table>
                <%!-- drill: none — aggregates over the window, not a list of requests; sort: none — chronological --%>
                <.live_component
                  module={IxwayWeb.DataTable}
                  id="performance-added-table"
                  rows={@report.series}
                  row_id={&DateTime.to_unix(&1.at)}
                >
                  <:col :let={p} label={String.capitalize(to_string(@report.bucket))}>
                    {bucket_label(p.at, @report.bucket)}
                  </:col>
                  <:col :let={p} label="Requests" align="right" class="tabular-nums">
                    {delimit(p.requests)}
                  </:col>
                  <:col :let={p} label="Added TTFT p50" align="right" class="tabular-nums">
                    {ms(p.added_p50)}
                  </:col>
                  <:col :let={p} label="Added TTFT p95" align="right" class="tabular-nums">
                    {ms(p.added_p95)}
                  </:col>
                </.live_component>
              </:table>
            </.viz>

            <div class="grid gap-4 xl:grid-cols-2">
              <.panel
                viz="performance-upstream-viz"
                id="performance-upstream"
                title="Upstream TTFT by backend"
                subtitle="p50; p95 in the table"
              >
                <:info label="About upstream TTFT">
                  From the start of the upstream call to its first byte. Each bar is a backend's
                  median; the table adds the 95th percentile.
                </:info>
                <.viz panel_toggle id="performance-upstream-viz">
                  <:chart>
                    <p :if={@report.backends == []} class="p-4 text-sm text-base-content/60">—</p>
                    <div :if={@report.backends != []} class="p-4">
                      <Charts.bar
                        id="performance-upstream-bars"
                        rows={upstream_rows(@report.backends)}
                        unit={:ms}
                        label="Upstream TTFT p50 by backend"
                      />
                    </div>
                  </:chart>
                  <:table>
                    <%!-- drill: none — aggregates over the window, not a list of requests; sort: none — alphabetical by backend --%>
                    <.live_component
                      module={IxwayWeb.DataTable}
                      id="performance-upstream-table"
                      rows={@report.backends}
                      row_id={&dom_id(&1.backend_id)}
                    >
                      <:col :let={b} label="Backend" class="font-mono">{b.backend_id}</:col>
                      <:col :let={b} label="Requests" align="right" class="tabular-nums">
                        {delimit(b.requests)}
                      </:col>
                      <:col :let={b} label="Upstream TTFT p50" align="right" class="tabular-nums">
                        {ms(b.upstream_p50)}
                      </:col>
                      <:col :let={b} label="Upstream TTFT p95" align="right" class="tabular-nums">
                        {ms(b.upstream_p95)}
                      </:col>
                    </.live_component>
                  </:table>
                </.viz>
              </.panel>

              <.panel
                viz="performance-failures-viz"
                id="performance-failures"
                title="Failures per day"
                subtitle="Errors, failovers, 429s"
              >
                <:info label="About failures">
                  Errors are upstream or gateway errors that are not a 429. Failovers are requests
                  whose routing tried more than one target. A request can be counted in more than one
                  kind.
                </:info>
                <% {days, series} = failure_series(@report) %>
                <.viz panel_toggle id="performance-failures-viz">
                  <:chart>
                    <Charts.line
                      :if={days != []}
                      id="performance-failures-chart"
                      series={series}
                      unit={:count}
                      label="Errors, failovers and 429s per day"
                    />
                    <p :if={days == []} class="p-4 text-sm text-base-content/60">—</p>
                  </:chart>
                  <:table>
                    <%!-- drill: none — aggregates over the window, not a list of requests; sort: none — chronological --%>
                    <.live_component
                      module={IxwayWeb.DataTable}
                      id="performance-failures-table"
                      rows={@report.failures}
                      row_id={&Date.to_iso8601(&1.day)}
                    >
                      <:col :let={f} label="Day">{Date.to_iso8601(f.day)}</:col>
                      <:col :let={f} label="Errors" align="right" class="tabular-nums">
                        {delimit(f.errors)}
                      </:col>
                      <:col :let={f} label="Failovers" align="right" class="tabular-nums">
                        {delimit(f.failovers)}
                      </:col>
                      <:col :let={f} label="429s" align="right" class="tabular-nums">
                        {delimit(f.rate_limited)}
                      </:col>
                    </.live_component>
                  </:table>
                </.viz>
              </.panel>
            </div>
          </div>
        </details>
      </div>
    </section>
    """
  end
end
