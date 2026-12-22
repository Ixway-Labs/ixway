defmodule IxwayWeb.SpendLive.Panels do
  @moduledoc "Spend trends, scoped breakdowns and accessible table alternatives."

  use IxwayWeb, :html

  import IxwayWeb.SpendLive.Links

  alias Ixway.Query.Filter

  alias IxwayWeb.{Breakdown, Charts, Drill, Filters}
  alias IxwayWeb.{Terms, TimeText}

  # Sorting keys for the By person table. Unknown (nil) sorts last either way.
  defp people_sort_key(row, :label), do: String.downcase(row.label)
  defp people_sort_key(%{unit: nil}, :unit), do: nil
  defp people_sort_key(row, :unit), do: String.downcase(row.unit)
  defp people_sort_key(%{cost_usd: nil}, :cost_usd), do: nil
  defp people_sort_key(row, :cost_usd), do: Decimal.to_float(row.cost_usd)
  defp people_sort_key(row, field), do: Map.get(row, field)

  # The unattributed row is pinned last whatever the sort: it is the
  # remainder, not a person to rank.
  defp sort_people(rows, sort) do
    {unattributed, people} = Enum.split_with(rows, &is_nil(&1.value))
    sort_rows(people, sort, &people_sort_key/2) ++ unattributed
  end

  attr :state, :atom, required: true, values: [:pending, :ready, :failed]
  attr :trend, :any, required: true, doc: "`trend_view/1`, or nil before the first read"
  attr :filter, Filter, required: true

  # The window's spend per bin (`SpendShare.totals/2`), at the grain the
  # window implies: hourly up to two days, daily beyond.
  @doc "Shows spend at the time grain appropriate to the selected window."
  @spec trend_panel(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def trend_panel(assigns) do
    ~H"""
    <.panel
      id="spend-trend"
      viz={if @trend && @trend.priced?, do: "spend-trend-viz"}
      title="Spend over time"
      subtitle={trend_subtitle(@trend, @filter)}
      aria-busy={to_string(@state == :pending)}
    >
      <:info label="About spend over time">
        Spend under this page's filters, per bin. A bin with unpriced requests shows its priced
        part with their count; a bin with nothing priced draws no bar. A bin with no requests is zero.
      </:info>
      <div :if={@state == :pending} id="spend-trend-loading" class="p-4" role="status">
        <span class="sr-only">Loading spend over time</span><span class="ix-skel"></span>
      </div>
      <p :if={@state == :failed} id="spend-trend-failed" class="p-4 text-sm">
        Spend over time could not be read.
      </p>
      <div :if={@state == :ready and not @trend.requests?} class="p-4">
        <.empty_state
          id="spend-trend-empty"
          reason={empty_reason(@filter)}
          title={empty_title(@filter, "requests")}
        />
      </div>
      <p
        :if={@state == :ready and @trend.requests? and not @trend.priced?}
        id="spend-trend-unpriced"
        class="p-4 text-sm text-muted"
      >
        No priced spend to chart.
      </p>
      <.viz
        :if={@state == :ready and @trend.priced?}
        panel_toggle
        id="spend-trend-viz"
        label="Spend over time"
        class="p-4"
      >
        <:chart>
          <Charts.stacked
            id="spend-trend-chart"
            x={@trend.x}
            series={@trend.series}
            unit={:usd}
            label="Spend per bin"
          />
        </:chart>
        <:table>
          <.trend_table buckets={@trend.buckets} grain={@trend.grain} />
        </:table>
      </.viz>
    </.panel>
    """
  end

  defp trend_subtitle(nil, filter), do: Filters.window_short(filter)

  defp trend_subtitle(%{step_days: days}, filter) when days > 1,
    do: "#{days}-day bins · #{Filters.window_short(filter)}"

  defp trend_subtitle(%{grain: :day}, filter), do: "Daily · #{Filters.window_short(filter)}"
  defp trend_subtitle(_trend, filter), do: "Hourly · #{Filters.window_short(filter)}"

  attr :buckets, :list, required: true
  attr :grain, :atom, required: true

  # The bars' exact figures: one row per bin.
  defp trend_table(assigns) do
    assigns = assign(assigns, :form, if(assigns.grain == :day, do: :date, else: :short))

    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="spend-trend-rows"
      rows={@buckets}
      row_id={&"spend-trend-#{DateTime.to_unix(&1.at)}"}
      label="Spend over time"
    >
      <:col :let={row} label="Time" sort={&DateTime.to_unix(&1.at)} field="time">
        {TimeText.display(row.at, @form)}
      </:col>
      <:col :let={row} label="Requests" sort={:requests} align="right" class="tabular-nums">
        {delimit(row.requests)}
      </:col>
      <:col
        :let={row}
        label={Terms.measure(:spend)}
        sort={&(&1.cost_usd && Decimal.to_float(&1.cost_usd))}
        field="cost_usd"
        align="right"
      >
        <.money amount={row.cost_usd} unpriced_count={row.unpriced} />
      </:col>
    </.live_component>
    """
  end

  # The page's DataTables, each a function component over only what its
  # cells read. A slot closes over its caller's assigns, and this page's are
  # large; a component keeps the table's copy of them small. So does a drill
  # built in a helper rather than written in `render/1`: a capture there
  # closes over the whole page too.
  attr :models, :list, required: true
  attr :filter, Filter, required: true
  attr :reader, :map, required: true, doc: "`AccessPolicy.link_admission/1`"

  @doc "Lists model and backend totals with composition links."
  @spec models_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def models_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="spend-models"
      rows={@models}
      page_key={{@filter, @models}}
      row_id={&"#{dom_id(&1.model)}-#{dom_id(&1.backend_id)}"}
      row_drill={&(&1.model && composition_href(&1, @filter, @reader))}
      sort={{:cost_usd, :desc}}
    >
      <:col :let={row} label="Model" sort={:model} class="font-medium">
        {row.model || Terms.missing(:model)}
      </:col>
      <:col :let={row} label="Backend" sort={:backend_id} class="text-base-content/70">
        {row.backend_id || "—"}
      </:col>
      <:col :let={row} label="Requests" sort={:requests} align="right">
        {delimit(row.requests)}
      </:col>
      <:col :let={row} label={Terms.measure(:input)} sort={:total_input_tokens} align="right">
        <.token_count count={row[:total_input_tokens]} />
      </:col>
      <:col :let={row} label={Terms.measure(:output)} sort={:output_tokens} align="right">
        <.token_count count={row.output_tokens} />
      </:col>
      <:col
        :let={row}
        label={Terms.measure(:spend)}
        sort={:cost_usd}
        align="right"
        width={260}
      >
        <.money amount={row.cost_usd} unpriced_count={row.unpriced} />
        <.cost_parts counters={row} class="block truncate" />
      </:col>
    </.live_component>
    """
  end

  attr :rows, :list, required: true
  attr :people?, :boolean, required: true
  attr :reader, :map, required: true, doc: "`AccessPolicy.link_admission/1`"

  @doc "Lists budget progress and request or owner drills for a key’s own window."
  @spec burndown_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def burndown_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="spend-burndown"
      rows={@rows}
      row_id={& &1.key_id}
      row_drill={&burndown_href(&1, @reader)}
      sort={{:fraction, :desc}}
    >
      <:col :let={row} label="Key" sort={:name} class="font-medium">{row.name}</:col>
      <:col
        :let={row}
        :if={@people?}
        label="Person"
        sort={&(&1.owner && &1.owner.name)}
        field={:person}
      >
        <.link
          :if={row.owner && burndown_person_href(row, @reader)}
          navigate={burndown_person_href(row, @reader)}
          class="link link-hover font-medium"
        >
          {row.owner.name}
        </.link>
        <span :if={row.owner && !burndown_person_href(row, @reader)} class="font-medium">
          {row.owner.name}
        </span>
        <span :if={is_nil(row.owner)} class="badge badge-ghost badge-sm">
          {Terms.missing(:owner)}
        </span>
      </:col>
      <:col :let={row} label="Window" sort={:window} class="text-base-content/70">
        {row.window}
      </:col>
      <:col :let={row} label={Terms.measure(:spend)} sort={:spent_usd} align="right">
        <.money amount={row.spent_usd} />
        <span
          :if={row[:estimated_usd]}
          id={"spend-burndown-estimated-#{row.key_id}"}
          class="block text-xs text-muted"
        >
          incl. <.money amount={row.estimated_usd} estimated />
        </span>
      </:col>
      <:col :let={row} label="Budget" sort={:budget_usd} align="right">
        <.money amount={row.budget_usd} />
      </:col>
      <:col :let={row} label="Remaining" sort={:remaining_usd} align="right">
        <.money amount={row.remaining_usd} />
      </:col>
      <:col :let={row} label="Used" sort={:fraction} align="right" class="tabular-nums">
        {percent(row.fraction)}
      </:col>
    </.live_component>
    """
  end

  attr :rows, :list, required: true
  attr :filter, Filter, required: true

  @doc "Lists repository contributions with scoped filters for missing values."
  @spec work_context_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def work_context_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="spend-work-context"
      rows={@rows}
      page_key={{@filter, @rows}}
      row_id={&dom_id(&1.value)}
      row_drill={&work_context_href(@filter, :work_repository, &1.value)}
      row_patch
    >
      <:col :let={row} label="Repository" sort={:value}>
        {row.value || Terms.missing(:repository)}
      </:col>
      <:col :let={row} label="Requests" sort={:requests} align="right" class="tabular-nums">
        {delimit(row.requests)}
      </:col>
      <:col :let={row} label={Terms.measure(:spend)} sort={:cost_usd} align="right">
        <.money amount={row.cost_usd} unpriced_count={row.unpriced} />
      </:col>
    </.live_component>
    """
  end

  attr :id, :string, required: true
  attr :heading, :string, required: true
  attr :slices, :list, required: true
  attr :href, :any, required: true
  attr :filter, Filter, required: true

  @doc "Renders the rows of a spend breakdown and their drill targets."
  @spec slice_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def slice_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id={@id}
      rows={@slices}
      page_key={{@filter, @slices}}
      row_id={&(&1.value || "unattributed")}
      row_drill={@href}
      sort={{:cost_usd, :desc}}
    >
      <:col :let={slice} label={@heading} sort={:label} class="font-medium">
        <span class={is_nil(slice.value) && "text-base-content/60 italic"}>{slice.label}</span>
      </:col>
      <:col :let={slice} label="Requests" sort={:requests} align="right">
        {delimit(slice.requests)}
      </:col>
      <:col :let={slice} label={Terms.measure(:input)} sort={:total_input_tokens} align="right">
        <.token_count count={slice[:total_input_tokens]} />
      </:col>
      <:col :let={slice} label={Terms.measure(:output)} sort={:output_tokens} align="right">
        <.token_count count={slice.output_tokens} />
      </:col>
      <:col
        :let={slice}
        label={Terms.measure(:spend)}
        sort={:cost_usd}
        align="right"
        width={260}
      >
        <.money amount={slice.cost_usd} unpriced_count={slice.unpriced} />
        <.cost_parts counters={slice} class="block truncate" />
      </:col>
    </.live_component>
    """
  end

  attr :people, :list, required: true, doc: "every (person, unit) row, biggest spend first"

  attr :chart_rows, :list,
    required: true,
    doc: "the breakdown's parts, from `people_breakdown_rows/3`"

  attr :colors, :map, required: true, doc: "`Breakdown.colors/2` over the parts"
  attr :total, :any, default: nil, doc: "the window's spend; what the parts leave is \"other\""
  attr :paging, :map, required: true
  attr :sort, :any, required: true
  attr :filter, Filter, required: true
  attr :reader, :map, required: true, doc: "`AccessPolicy.link_admission/1`"
  attr :export_href, :string, default: nil

  # The page's primary slice: who spent it. The biggest people first, the
  # whole roster behind it as a sortable, pageable table. Every row opens the
  # person; the unattributed remainder is pinned last.
  @doc "Sorts and pages spend by person, keeping the unattributed remainder last."
  @spec people_panel(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def people_panel(assigns) do
    {paged, page} = Pagination.page(sort_people(assigns.people, assigns.sort), assigns.paging)
    {attributed, _} = Enum.split_with(assigns.people, &(not is_nil(&1.value)))

    assigns =
      assign(assigns,
        paged: paged,
        page: page,
        n_people: attributed |> Enum.uniq_by(& &1.value) |> length()
      )

    ~H"""
    <Breakdown.breakdown
      id="spend-people"
      panel_id="spend-people-summary"
      title="Spend by person"
      subtitle={"#{delimit(@n_people)} people · #{Filters.window_short(@filter)}"}
      token_label="Input plus output by person"
      token_caption="input + output"
      rows={@chart_rows}
      colors={@colors}
      unit={:usd}
      total={@total}
      caption="spend"
      empty_reason={empty_reason(@filter)}
      empty_title={empty_title(@filter, "requests")}
    >
      <:info label="About people">
        Each request is resolved to its person: the asserted account first, then the key's owner.
      </:info>
      <:actions>
        <a
          :if={@export_href}
          id="spend-people-export"
          href={@export_href}
          class="link link-hover text-xs"
          download
        >
          Export CSV
        </a>
        <.link
          :if={Drill.to({:workforce, @filter}, %{via: :spend, reader: @reader})}
          id="spend-people-summary-drill"
          navigate={Drill.to({:workforce, @filter}, %{via: :spend, reader: @reader})}
          class="link link-primary text-xs"
        >
          Open in People →
        </.link>
      </:actions>
      <:table>
        <div class="ix-scroll-x overflow-x-auto">
          <table id="spend-people" class="table table-sm" data-pagination="server">
            <thead>
              <tr>
                <.sort_header label="Person" field={:label} table="people" sort={@sort} />
                <.sort_header label="Unit" field={:unit} table="people" sort={@sort} />
                <.sort_header
                  label="Requests"
                  field={:requests}
                  table="people"
                  sort={@sort}
                  align="right"
                />
                <.sort_header
                  label={Terms.measure(:spend)}
                  field={:cost_usd}
                  table="people"
                  sort={@sort}
                  align="right"
                />
                <th scope="col"><span class="sr-only">Person details</span></th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={row <- @paged}
                id={"people-#{row.value || "unattributed"}"}
                class={["hover:bg-base-200/50", is_nil(row.value) && "bg-base-200/40"]}
              >
                <td class={["font-medium", is_nil(row.value) && "italic text-base-content/60"]}>
                  <.link
                    :if={person_href(row, @filter, @reader)}
                    data-row-link
                    navigate={person_href(row, @filter, @reader)}
                    class="link link-hover"
                  >
                    {row.label}
                  </.link>
                  <span :if={!person_href(row, @filter, @reader)}>{row.label}</span>
                </td>
                <td class="text-base-content/70">{row.unit || "—"}</td>
                <td class="text-right">{delimit(row.requests)}</td>
                <td class="text-right">
                  <.money amount={row.cost_usd} unpriced_count={row.unpriced} />
                  <.cost_parts counters={row} class="block" />
                </td>
                <td class="text-right">
                  <.drill
                    id={"people-#{row.value || "unattributed"}-drill"}
                    href={person_href(row, @filter, @reader)}
                    kind={:scope}
                    label="This person"
                  />
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <.pager meta={@page} table="people" />
      </:table>
    </Breakdown.breakdown>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :scope, :any, required: true, doc: "the window and population this summary speaks for"
  attr :summary, :map, required: true, doc: "from `summarize/3`"
  attr :empty, :string, default: nil
  attr :href, :string, default: nil, doc: "the owning page, from `IxwayWeb.Drill`"
  attr :drill_label, :string, required: true
  attr :estimated, :boolean, default: false
  attr :row_id, :any, required: true, doc: "row -> DOM id"
  attr :total, :any, default: nil
  attr :detail, :any, default: nil, doc: "row -> the muted line under its label, or nil"
  attr :export_href, :string, default: nil, doc: "the owner's CSV export, when the viewer may"
  attr :export_id, :string, default: nil

  slot :info do
    attr :label, :string
  end

  slot :note
  slot :row, required: true

  # A secondary page's view of a report another page owns (O2): the top three
  # contributors, what is left, and one scoped drill into the owner. The
  # figures are the owner's own, over the same window and filters.
  @doc "Shows leading spend contributors and the remainder when the measure is additive."
  @spec summary_panel(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def summary_panel(assigns) do
    ~H"""
    <.panel
      id={@id}
      title={@title}
      subtitle={@scope}
      style={if(@estimated, do: "border-style: dashed")}
    >
      <:info :for={info <- @info} label={info.label}>{render_slot(info)}</:info>
      <:actions :if={@export_href}>
        <a id={@export_id} href={@export_href} class="link link-hover text-xs" download>
          Export CSV
        </a>
      </:actions>
      <div
        :if={@summary.rows == []}
        id={"#{@id}-empty"}
        class="px-4 py-3 text-sm text-base-content/60"
      >
        {@empty}
      </div>
      <div :if={@summary.rows != []} class="px-4 py-2">
        <ul class="divide-y divide-base-300 text-sm">
          <li
            :for={row <- @summary.rows}
            id={@row_id.(row)}
            class="flex items-baseline justify-between gap-3 py-1.5"
          >
            <span class="min-w-0 truncate">
              <span class="font-medium">{render_slot(@row, row)}</span>
              <span :if={@detail && @detail.(row)} class="block text-xs text-base-content/60">
                {@detail.(row)}
              </span>
            </span>
            <span class="shrink-0 text-right">
              <.money
                amount={summary_amount(row)}
                unpriced={is_nil(summary_amount(row))}
                unpriced_count={Map.get(row, :unpriced, 0)}
                estimated={@estimated}
              />
            </span>
          </li>
          <li
            :if={@summary.rest > 0}
            id={"#{@id}-remainder"}
            class="flex items-baseline justify-between gap-3 py-1.5 text-base-content/70"
          >
            <span>{delimit(@summary.rest)} more</span>
            <span :if={@summary.rest_usd} class="shrink-0 text-right">
              <.money amount={@summary.rest_usd} estimated={@estimated} />
            </span>
            <span
              :if={is_nil(@summary.rest_usd) and @summary.rest_unpriced == 0}
              class="shrink-0 text-base-content/30"
            >
              —
            </span>
            <span :if={@summary.rest_unpriced > 0} class="badge badge-warning badge-sm shrink-0">
              {delimit(@summary.rest_unpriced)} UNPRICED
            </span>
          </li>
          <li
            :if={@total}
            id={"#{@id}-total"}
            class="flex items-baseline justify-between gap-3 py-1.5 font-medium"
          >
            <span>
              Total <.basis_marker kind={:estimated} />
            </span>
            <span class="shrink-0 text-right"><.money amount={@total} estimated={@estimated} /></span>
          </li>
        </ul>
        <p :for={note <- @note} class="mt-2 text-xs text-base-content/60">{render_slot(note)}</p>
      </div>
      <div :if={@href} class="border-t border-base-300 px-4 py-2 text-right">
        <.link id={"#{@id}-drill"} navigate={@href} class="link link-primary text-xs">
          Open in {@drill_label} →
        </.link>
      </div>
    </.panel>
    """
  end

  # Rows carry their dollars under whichever key their owner's read uses.
  defp summary_amount(%{cost_usd: usd}), do: usd
  defp summary_amount(%{usd: usd}), do: usd
end
