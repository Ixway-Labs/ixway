defmodule IxwayWeb.OverviewLive.Panels do
  @moduledoc "Spend, usage trends, request volume and adoption for the organization overview."

  use IxwayWeb, :html

  alias Ixway.Org
  alias Ixway.Query.Filter

  alias IxwayWeb.{Breakdown, Charts, Drill, Filters, ScopeLine}
  alias IxwayWeb.TimeText

  # The page's DataTables, each a function component over only what its
  # cells read. A slot closes over its caller's assigns, and this page's (or
  # a panel's) are large; a component keeps the table's copy of them small.
  attr :rows, :list, required: true
  attr :filter, Filter, required: true
  attr :ctx, :map, required: true

  defp adoption_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="overview-adoption-table"
      rows={@rows}
      page_key={{@filter, @rows}}
      row_id={& &1.id}
      row_drill={&series_href(&1, @ctx)}
    >
      <:col :let={s} label="Unit" sort={:label} class="font-medium">{s.label}</:col>
      <:col :let={s} label="Active" sort={:active} align="right" class="tabular-nums">
        {delimit(s.active)}
      </:col>
      <:col :let={s} label="Members" sort={:members} align="right" class="tabular-nums">
        {delimit(s.members)}
      </:col>
      <:col
        :let={s}
        label="Adoption"
        sort={&adoption_share/1}
        field={:adoption}
        align="right"
        class="tabular-nums"
      >
        <span :if={s.roster_complete?}>{percent_of(s.active, s.members)}</span>
        <span :if={not s.roster_complete?} class="badge badge-ghost badge-sm">
          roster incomplete
        </span>
      </:col>
    </.live_component>
    """
  end

  attr :by, :atom, required: true
  attr :people?, :boolean, required: true

  # The one selector both spend panels follow.
  @doc "Selects the grouping for the spend breakdown, respecting people visibility."
  @spec spend_by_choice(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def spend_by_choice(assigns) do
    assigns =
      assign(
        assigns,
        :choices,
        [{:model, "Model"}, {:unit, "Business unit"}] ++
          if(assigns.people?, do: [{:people, "Top people"}], else: []) ++
          [{:work, "Work type"}]
      )

    ~H"""
    <div
      id="overview-spend-by"
      class="@container flex min-w-0 gap-0.5 overflow-x-auto"
      role="group"
      aria-label="Spend breakdown"
    >
      <button
        :for={{by, label} <- @choices}
        id={"overview-share-#{by}"}
        type="button"
        class={[
          "btn btn-sm shrink-0 whitespace-nowrap px-2",
          if(@by == by, do: "btn-neutral", else: "btn-ghost")
        ]}
        phx-click="share"
        phx-value-by={by}
        aria-label={label}
        title={label}
        aria-pressed={to_string(@by == by)}
      >
        <span class="hidden @min-[22rem]:inline">{label}</span>
        <span class="@min-[22rem]:hidden">{%{
          model: "Model",
          unit: "Unit",
          people: "People",
          work: "Work type"
        }[by]}</span>
      </button>
    </div>
    """
  end

  attr :has_result, :boolean, required: true
  attr :rows, :list, required: true
  attr :by, :atom, required: true
  attr :colors, :map, required: true
  attr :unattributed?, :boolean, default: false
  attr :state, :atom, required: true
  attr :filter, Filter, required: true
  attr :load_key, :any, required: true
  attr :read_at, :any, required: true
  attr :reader, :map, required: true, doc: "`AccessPolicy.link_admission/1`"

  # Spend share is a breakdown of spend by the selected dimension. What the
  # shared panel cannot draw stays here: the loading and failed states, and
  # the unattributed remainder with its own toggle and drill.
  @doc "Shows priced shares and unattributed spend for the current grouping."
  @spec share_panel(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def share_panel(assigns) do
    {unattributed, parts} = Enum.split_with(assigns.rows, &(Map.get(&1, :kind) == :unattributed))
    {other, named} = Enum.split_with(parts, &(Map.get(&1, :kind) == :other))
    unattributed = List.first(unattributed)
    drawn = named ++ if(assigns.unattributed?, do: List.wrap(unattributed), else: [])

    assigns =
      assigns
      |> assign(:unattributed, unattributed)
      |> assign(:unattributed_href, share_href_for(unattributed, assigns.filter, assigns.reader))
      |> assign(:parts, share_breakdown_rows(drawn, assigns.filter, assigns.reader))
      |> assign(:whole, share_whole(drawn ++ other))
      |> assign(:busy?, assigns.state in [:pending, :loading])

    ~H"""
    <div id="overview-share" aria-busy={to_string(@busy?)} class="min-w-0">
      <Breakdown.breakdown
        id="overview-share"
        title="Spend share"
        subtitle={
          if @read_at,
            do: ScopeLine.read(@filter, nil, @read_at),
            else: Filters.window_short(@filter)
        }
        rows={if @has_result, do: @parts, else: []}
        unit={:usd}
        total={@whole}
        caption="spend"
        colors={@colors}
        heading={share_heading(@by)}
        measure="Spend"
        columns={[%{label: "Requests", field: :requests, unit: :count}]}
        empty_reason={:window}
        empty_title="No requests in this breakdown"
      >
        <:info label="About spend share">
          Known request spend in the selected period and filters. Unpriced requests remain unknown.
          Work type is the serving turn's label, including overhead and unplaced requests.
        </:info>
        <:controls>
          <div
            :if={@busy?}
            id={"overview-share-load-#{@load_key}"}
            phx-mounted={@state == :pending && JS.push("refresh", value: %{section: "share"})}
            class={if @has_result, do: "sr-only", else: "p-4"}
            role="status"
          >
            <span class="sr-only">Loading spend share</span><span class="ix-skel"></span>
          </div>
          <div :if={@state == :failed} class="px-4 py-4 text-sm">Spend share could not be read.</div>
        </:controls>
        <:empty>
          <.empty_state
            :if={@state == :ready}
            id="overview-share-empty"
            reason={:window}
            title="No requests in this breakdown"
          />
        </:empty>
        <:footer>
          <%!-- outside the chart/table switch: unattributed spend is a remainder, never a leader, and its toggle governs the chart --%>
          <div
            :if={@unattributed}
            id="overview-share-unattributed"
            class="flex flex-wrap items-center gap-x-4 gap-y-1 border-t border-base-300 px-3 py-2 text-sm text-base-content/60"
          >
            <.link
              :if={@unattributed_href}
              id="overview-share-unattributed-drill"
              navigate={@unattributed_href}
              class="link link-hover"
            >
              Unattributed
            </.link>
            <span :if={!@unattributed_href}>Unattributed</span>
            <span class="tabular-nums">{delimit(@unattributed.requests)} requests</span>
            <span class="ml-auto tabular-nums">
              <.money amount={@unattributed.value} unpriced_count={@unattributed.unpriced} />
            </span>
            <label class="flex cursor-pointer items-center gap-2 text-xs">
              <input
                id="overview-share-unattributed-toggle"
                type="checkbox"
                class="toggle toggle-xs"
                checked={@unattributed?}
                phx-click="share_unattributed"
              /> Include unattributed
            </label>
          </div>
          <p
            :if={@state == :ready and Enum.any?(@rows, &(&1.unpriced > 0))}
            id="overview-share-unpriced"
            class="px-4 pb-3 text-sm text-muted"
          >
            {unpriced_text(Enum.sum_by(@rows, & &1.unpriced))}
          </p>
        </:footer>
      </Breakdown.breakdown>
    </div>
    """
  end

  defp share_heading(:model), do: "Model"
  defp share_heading(:unit), do: "Business unit"
  defp share_heading(:people), do: "Person"
  defp share_heading(:work), do: "Work type"

  # The breakdown's rows. A part with no priced request is flagged unpriced
  # rather than drawn as zero, and every part keeps its drill.
  defp share_breakdown_rows(parts, filter, reader) do
    for part <- parts do
      %{
        label: part.label,
        key: part.label,
        value: part.value,
        unpriced: is_nil(part.value) and part.unpriced > 0,
        unpriced_count: part.unpriced,
        requests: part.requests,
        drill: share_href(part.target, filter, reader)
      }
    end
  end

  # Everything the drawn parts and the folded "Other people" part add up to;
  # the breakdown draws the folded part as its "other".
  defp share_whole(parts) do
    case Enum.reject(parts, &is_nil(&1.value)) do
      [] -> nil
      known -> Enum.reduce(known, Decimal.new(0), &Decimal.add(&2, &1.value))
    end
  end

  # An unattributed part has no target of its own; its drill is the
  # unattributed bucket of People.
  defp share_href_for(nil, _filter, _reader), do: nil

  defp share_href_for(%{kind: :unattributed}, filter, reader),
    do:
      Drill.to({:principal, Org.unattributed_value()}, %{
        window: filter.time_range,
        via: :overview,
        reader: reader
      })

  # Every drill names the reader, so a part whose page would refuse them (a
  # unit-scoped leader and the request ledger) draws no link.
  defp share_href(nil, _filter, _reader), do: nil
  defp share_href({:model, nil}, _filter, _reader), do: nil

  defp share_href({:model, model}, filter, reader),
    do:
      Drill.to({:requests, Filter.put(filter, {:model, :eq, model})}, %{
        via: :overview,
        reader: reader
      })

  defp share_href({:activity, activity}, _filter, _reader)
       when activity in ["overhead", "unplaced"],
       do: nil

  defp share_href({:activity, activity}, filter, reader),
    do:
      Drill.to(
        {:insights, Filter.put(%{filter | entity: :sessions}, {:activity, :eq, activity})},
        %{via: :overview, reader: reader}
      )

  defp share_href(target, filter, reader),
    do: Drill.to(target, %{window: filter.time_range, via: :overview, reader: reader})

  attr :state, :atom, required: true
  attr :trend, :any, required: true
  attr :colors, :map, required: true
  attr :load_key, :any, required: true
  attr :filter, Filter, required: true
  attr :has_result, :boolean, required: true
  attr :reader, :map, required: true

  @doc "Draws the comparison series and its accessible table for the current window."
  @spec trend_panel(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def trend_panel(assigns) do
    ~H"""
    <.panel
      viz={if @has_result, do: "overview-trend-viz"}
      id="overview-trend"
      title="Spend over time"
      aria-busy={to_string(@state in [:pending, :loading])}
      subtitle={
        cond do
          @has_result && @state in [:pending, :loading] ->
            "Updating · showing #{Filters.window_short(@filter)}"

          @trend && @trend.step_days > 1 ->
            "#{@trend.step_days}-day bins"

          @trend && @trend.grain == :day ->
            "Daily"

          true ->
            "Hourly"
        end
      }
    >
      <:info label="About spend trends">
        Spend under the current filters, stacked by the selected breakdown. Unpriced requests remain unknown; empty periods are zero. Business units use historical placement and group floors; people require current disclosure permission.
      </:info>
      <div
        :if={@state in [:pending, :loading]}
        id={"overview-trend-load-#{@load_key}"}
        phx-mounted={@state == :pending && JS.push("refresh", value: %{section: "trend"})}
        class={if @has_result, do: "sr-only", else: "p-4"}
        role="status"
      >
        <span class="sr-only">Loading spend trend</span><span class="ix-skel"></span>
      </div>
      <p :if={@state == :failed} class="p-4 text-sm">Spend trend could not be read.</p>
      <.viz :if={@has_result} panel_toggle id="overview-trend-viz" label="Spend over time" class="p-4">
        <:chart>
          <.spend_chart_empty :if={!priced_parts?(@trend.series)} parts={@trend.series} />
          <Charts.stacked
            :if={priced_parts?(@trend.series)}
            id="overview-trend-chart"
            x={Enum.map(@trend.axis, &DateTime.to_iso8601/1)}
            series={trend_series(@trend, @filter, @reader, @colors)}
            unit={:usd}
            colors={@colors}
            label="Spend by selected breakdown over time"
          />
        </:chart>
        <:table>
          <.trend_table :if={priced_parts?(@trend.series)} trend={@trend} />
          <.spend_chart_empty :if={!priced_parts?(@trend.series)} parts={@trend.series} />
        </:table>
      </.viz>
    </.panel>
    """
  end

  attr :trend, :map, required: true

  # The stacked bars' exact figures: one row per bucket, one column per series.
  defp trend_table(assigns) do
    form = if assigns.trend.grain == :day, do: :date, else: :short

    assigns =
      assigns
      |> assign(:form, form)
      |> assign(:rows, Enum.map(assigns.trend.axis, &%{at: &1, series: assigns.trend.series}))
      |> assign(:columns, Enum.with_index(assigns.trend.series))

    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="overview-trend-rows"
      rows={@rows}
      row_id={&DateTime.to_iso8601(&1.at)}
      label="Spend over time"
    >
      <:col :let={row} label="Time" sort={&DateTime.to_unix(&1.at)} field="time">
        {TimeText.display(row.at, @form)}
      </:col>
      <:col
        :let={row}
        :for={{series, index} <- @columns}
        label={series.label}
        sort={&Charts.number(Map.get(Enum.at(&1.series, index).points, &1.at))}
        field={"series-#{index}"}
        align="right"
        class="is-num"
      >
        <.money amount={Map.get(Enum.at(row.series, index).points, row.at, Decimal.new(0))} />
      </:col>
    </.live_component>
    """
  end

  defp priced_parts?(parts), do: Enum.any?(parts, &(not is_nil(&1.value)))

  defp spend_chart_empty(assigns) do
    ~H"""
    <p class="py-2 text-sm text-muted">
      {if @parts == [], do: "No requests in this breakdown.", else: "No priced spend to chart."}
    </p>
    """
  end

  # The view colours its largest entities; a series it does not name would
  # wear the same "other" grey as every other unnamed one, so those are drawn
  # as one "other" series. The table behind the switch still lists each.
  defp trend_series(trend, filter, reader, colors) do
    {named, rest} =
      Enum.split_with(trend.series, &(is_nil(colors) or Map.has_key?(colors, &1.label)))

    named_series =
      for row <- named do
        %{
          key: row.label,
          points:
            for(
              at <- trend.axis,
              do:
                {DateTime.to_iso8601(at), Map.get(row.points, at, Decimal.new(0)),
                 share_href(row.target, filter, reader)}
            )
        }
      end

    named_series ++ other_series(rest, trend.axis)
  end

  defp other_series([], _axis), do: []

  defp other_series(rows, axis) do
    points =
      for at <- axis do
        total =
          Enum.reduce(rows, Decimal.new(0), fn row, acc ->
            Decimal.add(acc, Map.get(row.points, at) || Decimal.new(0))
          end)

        {DateTime.to_iso8601(at), total}
      end

    [%{key: "other", points: points}]
  end

  attr :units, :map, required: true
  attr :filter, Filter, required: true
  attr :reader, :map, required: true

  # Adoption per unit is stated only where the roster is marked complete
  # (`Ixway.Org.adoption/2`'s rule): otherwise the active count stands alone.
  @doc "Lists active members by unit with links scoped to the reporting window."
  @spec adoption_panel(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def adoption_panel(assigns) do
    ctx = %{window: assigns.filter.time_range, via: :overview, reader: assigns.reader}
    assigns = assign(assigns, :rows, Enum.filter(assigns.units.series, &(&1.key == :unit)))
    assigns = assign(assigns, :ctx, ctx)

    ~H"""
    <.panel :if={@rows != []} id="overview-adoption" title="Adoption by unit" subtitle="Active people">
      <:info label="About adoption">
        People with requests in the window against the unit's active roster. Withheld until every
        unit under it has its roster marked complete.
      </:info>
      <.adoption_table rows={@rows} filter={@filter} ctx={@ctx} />
    </.panel>
    """
  end

  # An incomplete roster states no adoption, so it sorts with the unknowns.
  defp adoption_share(%{roster_complete?: true, members: members, active: active})
       when is_number(active) and is_number(members) and members > 0,
       do: active / members

  defp adoption_share(_series), do: nil

  defp series_href(%{key: :unit, id: id}, ctx), do: Drill.to({:org_unit, id}, ctx)

  attr :buckets, :list, required: true
  attr :filter, Filter, required: true
  attr :reader, :map, required: true

  # Requests per hour, drawn by the shared stacked-bars chart (one series) with
  # the same figures one click away as a table. A bar is one hour's requests;
  # where the reader can open the ledger, an hour with traffic drills to it
  # narrowed to that hour (the absolute range, since "this hour" is not a
  # preset). Every hour, including measured empty ones, is named and
  # keyboard-readable.
  @doc "Shows hourly request volume with a scoped ledger link for each nonempty bucket."
  @spec volume_viz(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def volume_viz(assigns) do
    ledger? = Drill.to({:requests, assigns.filter}, %{reader: assigns.reader}) != nil

    rows =
      for bucket <- assigns.buckets do
        href =
          if ledger? and bucket.count > 0, do: hour_href(bucket, assigns.filter, assigns.reader)

        Map.put(bucket, :href, href)
      end

    assigns = assign(assigns, rows: rows)

    ~H"""
    <.viz id="overview-volume-viz" panel_toggle label="Request volume" class="p-4">
      <:chart>
        <Charts.stacked
          id="overview-histogram"
          x={Enum.map(@rows, &DateTime.to_iso8601(&1.at))}
          series={[
            %{
              key: "Requests",
              points: for(row <- @rows, do: {DateTime.to_iso8601(row.at), row.count, row.href})
            }
          ]}
          unit={:count}
          label="Requests per hour"
        />
      </:chart>
      <:table>
        <.live_component
          module={IxwayWeb.DataTable}
          id="overview-volume-rows"
          rows={@rows}
          row_id={&DateTime.to_iso8601(&1.at)}
          label="Requests per hour"
        >
          <:col :let={row} label="Hour" sort={&DateTime.to_unix(&1.at)} field="hour">
            <.link :if={row.href} navigate={row.href} class="link">
              {TimeText.display(row.at, :short)}
            </.link>
            <span :if={!row.href}>{TimeText.display(row.at, :short)}</span>
          </:col>
          <:col
            :let={row}
            label="Requests"
            sort={& &1.count}
            field="requests"
            align="right"
            class="is-num"
          >
            {delimit(row.count)}
          </:col>
        </.live_component>
      </:table>
    </.viz>
    """
  end

  # The bar's hour as an absolute range, with the page's own clauses kept:
  # the bar counted requests under this filter, and the ledger it opens
  # must be the same slice.
  defp hour_href(%{at: at}, filter, reader) do
    Drill.to(
      {:requests,
       %{filter | time_range: %{window: nil, from: at, to: DateTime.add(at, 1, :hour)}}},
      %{via: :overview, reader: reader}
    )
  end
end
