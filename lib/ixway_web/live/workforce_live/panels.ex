defmodule IxwayWeb.WorkforceLive.Panels do
  @moduledoc "Workforce totals, unit breakdowns and person details within the admitted reporting population."

  use IxwayWeb, :html

  import IxwayWeb.ExploreLink, only: [explore_link: 1]

  import IxwayWeb.OverviewShared, only: [saving_tone: 1]

  import IxwayWeb.WorkforceOutputs, only: [outputs_tile: 1]

  alias Ixway.Observe.Extract.Insights
  alias Ixway.Observe.Spend
  alias Ixway.Org
  alias Ixway.Org.Gate
  alias Ixway.Query.Filter

  alias IxwayWeb.{Breakdown, Charts, Drill, ExploreLink, Filters, PeriodDelta, PersonProse}
  alias IxwayWeb.TimeText

  attr :level, :map, required: true
  attr :session_count, :integer, required: true
  attr :waste, :any, required: true
  attr :scope_filter, Filter, required: true
  attr :ctx, :map, required: true
  attr :deltas, :any, required: true
  attr :lead_unit, :atom, required: true, values: [:spend, :tokens]

  # One row, at most five tiles, one hero. Dollars lead; when fewer than half
  # of the requests in scope are priced the token tile takes the hero, Spend
  # stays as a labelled subtotal with its coverage, and Saved vs baseline (a
  # dollar figure with nothing to compare against) makes room for it.
  @doc "Selects the leading spend or token tile according to pricing coverage."
  @spec stat_row(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def stat_row(assigns) do
    ~H"""
    <div id="workforce-stats" class="ix-stats">
      <.token_tile
        :if={@lead_unit == :tokens}
        id="workforce-tokens"
        icon="hero-circle-stack"
        tone={:hero}
        input={@level.total[:total_input_tokens]}
        output={@level.total.output_tokens}
        cache_read={@level.total[:cache_read_tokens]}
      />
      <%!-- drill: none — a money tile does not drill (ADR-0064); the count tiles beside it do --%>
      <.stat
        id="workforce-spend"
        label={if @lead_unit == :tokens, do: "Spend, subtotal", else: "Spend"}
        icon="hero-banknotes"
        tone={if @lead_unit == :spend, do: :hero, else: :neutral}
        hint={@lead_unit == :tokens && priced_coverage(@level.total)}
        delta={money_delta(@deltas, :spend, :down)}
      >
        <.money compact amount={@level.total.cost_usd} unpriced_count={@level.total.unpriced} />
        <:note :if={@level.total.cost_usd && cost_parts_text(@level.total)}>
          <.cost_parts id="workforce-spend-parts" counters={@level.total} />
        </:note>
      </.stat>
      <.stat
        id="workforce-requests"
        label="Requests"
        icon="hero-list-bullet"
        href={Drill.to({:requests, @scope_filter}, @ctx)}
        delta={stat_delta(@deltas, :requests, :up)}
      >
        <.metric_number value={@level.total.requests} />
      </.stat>
      <.stat
        id="workforce-sessions-count"
        label="Sessions"
        icon="hero-chat-bubble-left-right"
        href={Drill.to({:sessions, @scope_filter}, @ctx)}
        delta={stat_delta(@deltas, :sessions, :up)}
      >
        <.metric_number value={@session_count} />
        <:info label="About sessions">Conversational sessions only.</:info>
      </.stat>
      <.stat
        id="workforce-waste"
        label="Waste"
        icon="hero-exclamation-triangle"
        tone={:warning}
        delta={stat_delta(@deltas, :waste, :down)}
        href={Drill.to({:waste, @scope_filter}, @ctx)}
      >
        <.money
          compact
          amount={@waste && @waste.total_usd}
          unpriced_count={@waste && @waste.unpriced}
        />
        <:info label="About waste">
          Waste is a named part of Spend: recorded money, not an estimate.
        </:info>
      </.stat>
      <%!--
        `saving_tone/1`: a unit that cost more than its baseline is a loss,
        and a loss painted green is the page lying in the flattering direction.
      --%>
      <%!-- drill: none — a money tile --%>
      <.stat
        :if={@lead_unit == :spend}
        id="workforce-saved"
        label={IxwayWeb.Terms.measure(:saved) <> " vs baseline"}
        icon="hero-scale"
        tone={saving_tone(@level.total.saving_usd)}
        delta={money_delta(@deltas, :saved, :up)}
      >
        <%!-- As on Overview and Personal: an unknown saving is `—`, the unpriced count is Spend's --%>
        <.money compact amount={@level.total.saving_usd} />
      </.stat>
    </div>
    """
  end

  # "412 of 1,000 requests priced": what the Spend subtotal covers.
  defp priced_coverage(%{requests: requests, unpriced: unpriced}) when is_integer(requests) do
    "#{delimit(max(requests - (unpriced || 0), 0))} of #{delimit(requests)} requests priced"
  end

  defp priced_coverage(_total), do: nil

  # Period over period: the change against the previous window of
  # the same length, on the tile. `nil` — an unbounded window, or a figure
  # unknown on either side — draws no delta, so the tile reads as a bare
  # figure. `good` is the direction that is better for this figure.
  defp stat_delta(nil, _key, _good), do: nil

  defp stat_delta(deltas, key, good), do: deltas |> Map.get(key) |> PeriodDelta.tile(good)

  # Money compares only when both windows are wholly priced — the rule the
  # Overview and Personal tiles apply (`IxwayWeb.Me.Shared.period_delta/3`):
  # a partial total against a partial total is a comparison of whatever
  # happened to have a price, so it draws nothing.
  defp money_delta(%{unpriced: %{current: 0, previous: 0}} = deltas, key, good),
    do: stat_delta(deltas, key, good)

  defp money_delta(_deltas, _key, _good), do: nil

  attr :coverage, :any, required: true

  @doc "Shows how much activity the current analysis covers."
  @spec coverage_line(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def coverage_line(assigns) do
    ~H"""
    <p
      :if={@coverage}
      id="workforce-coverage"
      class="flex items-center gap-1 text-xs text-base-content/60"
    >
      Labels {percent_of(@coverage.labeled_turns, @coverage.turns)} · summaries {percent_of(
        @coverage.summarized_sessions,
        @coverage.sessions
      )}
      <.info label="About label coverage">
        Labels on {@coverage.labeled_turns} of {@coverage.turns} turns; summaries on {@coverage.summarized_sessions} of {@coverage.sessions} conversations.
        <span :if={@coverage.models != []}>Labeled by {Enum.join(@coverage.models, ", ")}.</span>
        <span :if={@coverage.taxonomies != []}>
          Taxonomy {Enum.join(@coverage.taxonomies, ", ")}.
        </span>
      </.info>
    </p>
    """
  end

  attr :level, :map, required: true
  attr :rows, :map, required: true
  attr :colors, :map, required: true
  attr :ctx, :map, required: true
  attr :filter, Filter, required: true

  # The drillable core. Units first, then the principals placed here, then
  # what the gate folded (stated, never silent), then — at the org — the
  # unattributed remainder, which is never omitted.
  @doc "Displays the gated unit and principal rows with the unattributed remainder."
  @spec children_panel(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def children_panel(assigns) do
    ~H"""
    <Breakdown.breakdown
      id="workforce-children"
      title="Spend by person"
      subtitle="Summing to the total"
      label="Spend by unit and person"
      token_label="Input plus output tokens by unit and person"
      rows={child_rows(@rows, @level, @ctx)}
      unit={:usd}
      total={@level.total.cost_usd}
      token_total={totals_tokens(@level.total)}
      caption="spend"
      colors={@colors}
      heading="Name"
      measure={IxwayWeb.Terms.measure(:spend)}
      token_measure="Input + output"
      empty_reason={empty_reason(@filter)}
      empty_title="Nobody placed here yet"
    >
      <:info label="About this table">
        {children_info(@level.scope)}
        <span :if={@level.scope != :org} class="block">
          Spend nobody claims sits at the organization level, outside this unit's total.
        </span>
      </:info>
      <:actions>
        <%!--
          The scope's spend by person in Data Explorer, over this window: one more
          dimension, or the rows as CSV, without rebuilding the filter.
        --%>
        <.explore_link
          id="workforce-children-explore"
          filter={@filter}
          spec={
            ExploreLink.spec(
              @filter,
              ["principal"],
              [%{"sum" => "cost_usd"}, %{"count" => true}],
              %{"order_by" => [%{"sum_cost_usd" => "desc"}]}
            )
          }
        />
      </:actions>
      <:empty>
        <.children_table rows={@rows} level={@level} ctx={@ctx} />
      </:empty>
      <:table>
        <.children_table rows={@rows} level={@level} ctx={@ctx} />
      </:table>
    </Breakdown.breakdown>
    """
  end

  attr :rows, :map, required: true
  attr :level, :map, required: true
  attr :ctx, :map, required: true

  # The conserving table: units, then people, then the stated remainders, and a
  # Total row, so a reader can see the rows sum to the total above. It is an
  # accounting table, which is why it keeps a Total row of its own.
  defp children_table(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <%!-- sort: none — units, then people, then the stated remainders; conserves to the total --%>
      <table id="workforce-children" class="table table-sm">
        <thead>
          <tr>
            <th>Name</th>
            <th class="text-right">Active</th>
            <th class="text-right">Requests</th>
            <th class="text-right">Unpriced</th>
            <th class="text-right">Spend</th>
            <th class="text-right">{IxwayWeb.Terms.measure(:input)}</th>
            <th class="text-right">{IxwayWeb.Terms.measure(:output)}</th>
            <th class="text-right">Share</th>
            <th class="text-right">Saved vs baseline</th>
            <th scope="col"><span class="sr-only">Details</span></th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows.rows} id={row_id(row)} class="hover:bg-base-200/50">
            <td class="font-medium">
              <div class="flex flex-wrap items-center gap-1.5">
                <.icon
                  name={if row.grain == :unit, do: "hero-building-office-2", else: "hero-user"}
                  class="size-3.5 text-base-content/50"
                />
                <span>{row.label}</span>
                <span
                  :if={row.kind not in ["human", "custom"]}
                  class="badge badge-ghost badge-xs"
                >
                  {row.kind}
                </span>
              </div>
              <p :if={row[:unit]} class="text-xs font-normal text-base-content/60">
                {row.unit}
              </p>
            </td>
            <td class="text-right">
              <span :if={row.grain == :unit}>{delimit(row.members)}</span>
              <span :if={row.grain == :principal} class="text-base-content/30">—</span>
            </td>
            <td class="text-right">{delimit(row.totals.requests)}</td>
            <td class="text-right"><.unpriced_cell count={row.totals.unpriced} /></td>
            <td class="text-right">
              <.money amount={row.totals.cost_usd} />
              <.cost_parts counters={row.totals} class="block" />
            </td>
            <td class="text-right"><.token_count count={row.totals[:total_input_tokens]} /></td>
            <td class="text-right"><.token_count count={row.totals.output_tokens} /></td>
            <td class="text-right">{percent_of(row.totals.cost_usd, @level.total.cost_usd)}</td>
            <td class="text-right"><.money amount={row.totals.saving_usd} /></td>
            <td class="text-right">
              <.drill
                href={Drill.to(row_target(row), @ctx)}
                kind={:scope}
                label={"Open #{row.label}"}
                id={row_id(row) <> "-drill"}
              />
            </td>
          </tr>
          <tr :if={@rows.folded} id="workforce-folded" class="italic text-base-content/60">
            <td colspan="10">
              <.icon name="hero-eye-slash" class="size-3.5" /> {Gate.folded_label(@rows.folded)}
            </td>
          </tr>
          <tr
            :if={@rows.suppressed}
            id="workforce-suppressed"
            class="italic text-base-content/60"
          >
            <td colspan="10">
              <.icon name="hero-eye-slash" class="size-3.5" />
              {Gate.suppressed_label(@rows.suppressed)}
            </td>
          </tr>
          <tr :if={@level.unattributed} id="workforce-unattributed" class="text-base-content/60">
            <td class="italic">
              Unattributed
              <p class="text-xs font-normal">
                {length(@level.unattributed.identities)} identities not linked to anyone
                <.link
                  :if={@level.unattributed.identities != []}
                  id="workforce-unclaimed"
                  navigate={IxwayWeb.Configure.tab_path("organization", "unassigned")}
                  class="link link-primary"
                >
                  assign
                </.link>
              </p>
            </td>
            <td class="text-right">—</td>
            <td class="text-right">
              {delimit(@level.unattributed.totals.requests)}
            </td>
            <td class="text-right">
              <.unpriced_cell count={@level.unattributed.totals.unpriced} />
            </td>
            <td class="text-right">
              <.money amount={@level.unattributed.totals.cost_usd} />
              <.cost_parts counters={@level.unattributed.totals} class="block" />
            </td>
            <td class="text-right">
              <.token_count count={@level.unattributed.totals[:total_input_tokens]} />
            </td>
            <td class="text-right">
              <.token_count count={@level.unattributed.totals.output_tokens} />
            </td>
            <td class="text-right">
              {percent_of(@level.unattributed.totals.cost_usd, @level.total.cost_usd)}
            </td>
            <td class="text-right">
              <.money amount={@level.unattributed.totals.saving_usd} />
            </td>
            <td class="text-right">
              <.drill
                href={Drill.to({:principal, Org.unattributed_value()}, @ctx)}
                kind={:scope}
                label="Open the unattributed remainder"
                id="workforce-unattributed-drill"
              />
            </td>
          </tr>
          <tr
            :if={
              @rows.rows == [] and is_nil(@rows.folded) and is_nil(@rows.suppressed) and
                is_nil(@level.unattributed)
            }
            id="workforce-children-empty"
          >
            <td colspan="10" class="text-base-content/60">Nobody placed here yet.</td>
          </tr>
        </tbody>
        <tfoot>
          <tr id="workforce-children-total" class="font-medium">
            <td>Total</td>
            <td></td>
            <td class="text-right">{delimit(@level.total.requests)}</td>
            <td class="text-right"><.unpriced_cell count={@level.total.unpriced} /></td>
            <td class="text-right">
              <.money amount={@level.total.cost_usd} />
              <.cost_parts counters={@level.total} class="block" />
            </td>
            <td class="text-right">
              <.token_count count={@level.total[:total_input_tokens]} />
            </td>
            <td class="text-right"><.token_count count={@level.total.output_tokens} /></td>
            <td class="text-right">
              {percent_of(@level.total.cost_usd, @level.total.cost_usd)}
            </td>
            <td class="text-right"><.money amount={@level.total.saving_usd} /></td>
            <td></td>
          </tr>
        </tfoot>
      </table>
    </div>
    """
  end

  defp row_id(%{grain: :unit, id: id}), do: "workforce-unit-#{id}"
  defp row_id(%{grain: :principal, id: id}), do: "workforce-person-#{id}"

  defp row_target(%{grain: :unit, id: id}), do: {:org_unit, id}
  defp row_target(%{grain: :principal, id: id}), do: {:principal, id}

  defp children_info(:org),
    do:
      "Units, the people and agents in no unit, and the unattributed remainder — summing to the total."

  defp children_info({:unit, _unit}),
    do:
      "Child units and the people and agents placed directly here — summing to the unit's total."

  defp children_info(_scope), do: ""

  # One part per row the gate lets through, and the unattributed remainder,
  # which is never omitted. A folded or suppressed row is no part: the table
  # states what was folded, and the panel's "other" is what the rows leave of
  # the total. People are keyed by their id so a person wears one colour here
  # and in the spend map.
  defp child_rows(rows, level, ctx) do
    parts =
      for row <- rows.rows,
          do: part(row_key(row), row.label, row.totals, Drill.to(row_target(row), ctx))

    case level.unattributed do
      nil ->
        parts

      unattributed ->
        parts ++
          [
            part(
              Org.unattributed_value(),
              IxwayWeb.Terms.missing(:person),
              unattributed.totals,
              Drill.to({:principal, Org.unattributed_value()}, ctx)
            )
          ]
    end
  end

  defp part(key, label, totals, drill) do
    %{
      key: key,
      label: label,
      value: totals.cost_usd,
      tokens: totals_tokens(totals),
      unpriced_count: totals.unpriced,
      drill: drill
    }
  end

  defp row_key(%{grain: :unit, id: id}), do: {:unit, id}
  defp row_key(%{grain: :principal, id: id}), do: id

  # Input plus output; nil while Input is unknown for the window.
  defp totals_tokens(totals),
    do: Charts.input_output_total(totals[:total_input_tokens], totals.output_tokens)

  attr :count, :integer, required: true

  defp unpriced_cell(assigns) do
    ~H"""
    <span :if={@count == 0} class="text-base-content/30">—</span>
    <span :if={@count > 0} class="badge badge-warning badge-sm">{@count}</span>
    """
  end

  # What the narratives switch withheld on the rows this view shows, as the
  # subject of the notice, or `nil` when nothing was: a person whose
  # sessions were never labeled has no purpose to withhold.
  defp withheld_prose(%{gate: gate, sessions: sessions, products: products}) do
    purposes? =
      sessions.recent |> Enum.take(25) |> Enum.any?(&Gate.prose_withheld?(gate, &1.purpose))

    titles? =
      products.recent |> Enum.take(25) |> Enum.any?(&Gate.prose_withheld?(gate, &1.title))

    case {purposes?, titles?} do
      {true, true} -> "Session purposes and output titles"
      {true, false} -> "Session purposes"
      {false, true} -> "Output titles"
      {false, false} -> nil
    end
  end

  attr :level, :map, required: true
  attr :products, :map, required: true
  attr :person_pages, :map, required: true
  attr :identities, :list, required: true
  attr :sessions, :map, required: true
  attr :gate, Gate, required: true
  attr :can_change_narratives, :boolean, default: false
  attr :ctx, :map, required: true

  attr :filter, Filter, required: true

  # The leaf: who this is (identities, owner for an agent) and their recent
  # conversations. Purpose is prose and falls under the gate; what it
  # withheld is stated once, above both tables, and only when something was.
  @doc "Lists sessions and outputs in the selected person’s scope."
  @spec person_panel(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def person_panel(assigns) do
    assigns = assign(assigns, :withheld, withheld_prose(assigns))

    ~H"""
    <div class="space-y-4">
      <PersonProse.notice
        :if={@withheld}
        id="workforce-prose-withheld"
        what={@withheld}
        can_change={@can_change_narratives}
      />
      <.panel title="Recent sessions" subtitle="Newest first">
        <:actions>
          <.link
            navigate={Drill.to({:sessions, %{@filter | entity: :sessions}}, @ctx)}
            class="link link-primary"
          >All sessions →</.link>
        </:actions>
        <:info label="About purpose">
          The purpose is the session label's. Beside a named person it shows only while {Gate.narratives_setting()} is on.
        </:info>
        <div :if={@sessions.recent == []}>
          <.empty_state reason={empty_reason(@filter)} title={empty_title(@filter, "sessions")} />
        </div>
        <div :if={@sessions.recent != []} class="overflow-x-auto">
          <%!-- sort: none — newest first --%>
          <table id="workforce-sessions" class="table table-sm" data-pagination="server">
            <thead>
              <tr>
                <th>Session</th>
                <th class="text-right">Requests</th>
                <th class="text-right">Spend</th>
                <th class="text-right">{IxwayWeb.Terms.measure(:last_activity)}</th>
                <th scope="col"><span class="sr-only">Session details</span></th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={row <- Enum.take(@sessions.recent, 25)}
                id={"workforce-session-#{session_key(row)}"}
              >
                <td>
                  <span :if={Gate.prose(@gate, row.purpose)} class="font-medium">
                    {row.purpose}
                  </span>
                  <span
                    :if={is_nil(Gate.prose(@gate, row.purpose))}
                    class="font-mono text-xs text-base-content/60"
                  >
                    {String.slice(session_key(row), 0, 8)}
                  </span>
                  <p :if={Gate.prose_withheld?(@gate, row.purpose)}>
                    <PersonProse.mark what="purpose" />
                  </p>
                </td>
                <td class="text-right">{delimit(row.requests)}</td>
                <td class="text-right"><.money amount={row.cost_usd} /></td>
                <td class="text-right text-xs" title={TimeText.format(row.last_at, :second)}>
                  {TimeText.display(row.last_at, :short)}
                </td>
                <td class="text-right">
                  <.drill
                    href={Drill.to({:session, row.id}, @ctx)}
                    kind={:detail}
                    label="Open session"
                    id={"workforce-session-#{session_key(row)}-drill"}
                  />
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <.person_pager
          table="sessions"
          page={@person_pages["sessions"]}
          more={length(@sessions.recent) > 25}
        />
      </.panel>
      <.panel title="Recent outputs" subtitle="Newest first">
        <:actions>
          <.link navigate={Drill.to({:outputs, @filter}, @ctx)} class="link link-primary">All outputs →</.link>
        </:actions>
        <.live_component
          module={IxwayWeb.DataTable}
          id="workforce-person-output-table"
          rows={Enum.take(@products.recent, 25)}
          paginate={false}
          row_id={& &1.id}
          row_drill={&Drill.to({:output, &1.id}, @ctx)}
        >
          <:col
            :let={row}
            label="Output"
          >
            {Gate.prose(@gate, row.title) || IxwayWeb.Terms.humanize(row.kind)}
          </:col>
          <:col :let={row} label="Kind">{row.kind}</:col>
          <:col :let={row} label={IxwayWeb.Terms.measure(:time)}>
            {TimeText.display(row.observed_at, :short)}
          </:col>
        </.live_component>
        <.empty_state
          :if={@products.recent == []}
          reason={empty_reason(@filter)}
          title={empty_title(@filter, "outputs")}
        />
        <.person_pager
          table="outputs"
          page={@person_pages["outputs"]}
          more={length(@products.recent) > 25}
        />
      </.panel>
    </div>
    """
  end

  attr :level, :map, required: true
  attr :identities, :list, required: true
  attr :ctx, :map, required: true

  @doc "Shows the attribution claims associated with the selected person."
  @spec person_identity(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def person_identity(assigns) do
    ~H"""
    <.panel title="Identity" subtitle="Claims on these requests">
      <div class="flex flex-wrap items-center gap-x-6 gap-y-2 px-4 py-3 text-sm">
        <p :if={match?({:principal, %{kind: kind}} when kind != "human", @level.scope)}>
          <.owner principal={elem(@level.scope, 1)} ctx={@ctx} />
        </p>
        <p :if={@level.scope == :unattributed} class="text-xs text-base-content/60">
          Assign unclaimed identities in Settings › Organization. Refresh the report to see the updated attribution.
          <.link
            id="workforce-unclaimed"
            navigate={IxwayWeb.Configure.tab_path("organization", "unassigned")}
            class="link link-primary"
          >
            Assign
          </.link>
        </p>
        <ul
          id="workforce-identities"
          class="flex flex-wrap items-center gap-x-6 gap-y-2 font-mono text-xs"
        >
          <li :if={@identities == []} class="text-base-content/60">none in this window</li>
          <li :for={identity <- @identities} id={"workforce-identity-#{dom_id(identity)}"}>
            <.identity composite={identity} />
          </li>
        </ul>
      </div>
    </.panel>
    """
  end

  attr :table, :string, required: true
  attr :page, :integer, required: true
  attr :more, :boolean, required: true

  defp person_pager(assigns) do
    ~H"""
    <nav
      :if={@page > 1 or @more}
      aria-label={"Recent #{@table} pages"}
      class="ix-pager border-t border-base-300 px-4 py-3"
    >
      <button
        type="button"
        class="btn btn-sm"
        phx-click="person_page"
        phx-value-table={@table}
        phx-value-page={@page - 1}
        disabled={@page == 1}
      >Previous</button>
      <span class="text-sm tabular-nums">Page {@page}</span>
      <button
        type="button"
        class="btn btn-sm"
        phx-click="person_page"
        phx-value-table={@table}
        phx-value-page={@page + 1}
        disabled={!@more}
      >Next</button>
    </nav>
    """
  end

  attr :models, :list, required: true
  attr :sessions, :map, required: true
  attr :products, :map, required: true
  attr :gate, Gate, required: true
  attr :filter, Filter, required: true
  attr :colors, :map, required: true
  attr :activity, :list, required: true
  attr :debt, :any, required: true
  attr :scope_filter, Filter, required: true
  attr :ctx, :map, required: true

  @doc "Summarizes the selected person’s model usage and sessions."
  @spec person_overview(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def person_overview(assigns) do
    ~H"""
    <div id="workforce-person-overview" class="space-y-4">
      <div class="grid gap-4 xl:grid-cols-2">
        <Breakdown.breakdown
          id="workforce-person-models"
          title="Spend by model"
          subtitle="Selected person and period"
          label="Person spend by model"
          rows={person_models(@models, @filter, @ctx)}
          unit={:usd}
          caption="spend"
          colors={@colors}
          heading="Model"
          measure={IxwayWeb.Terms.measure(:spend)}
          token_measure="Input + output"
          columns={[%{label: "Requests", field: :requests, unit: :count}]}
          empty_reason={empty_reason(@filter)}
          empty_title={empty_title(@filter, "models")}
        />
        <Breakdown.breakdown
          id="workforce-person-composition"
          title="Session composition"
          subtitle="Selected person and period"
          label="Sessions by archetype"
          rows={archetype_rows(@sessions.archetypes, @filter, @ctx)}
          unit={:count}
          caption="sessions"
          heading="Archetype"
          measure="Sessions"
          columns={[%{label: "Spend", field: :cost_usd, unit: :usd}]}
          empty_reason={empty_reason(@filter)}
          empty_title={empty_title(@filter, "sessions")}
        >
          <:footer>
            <.summaries
              activity={@activity}
              residual={Insights.residual_labels()}
              sessions={@sessions}
              products={@products}
              debt={@debt}
              scope_filter={@scope_filter}
              ctx={@ctx}
            />
          </:footer>
        </Breakdown.breakdown>
      </div>
    </div>
    """
  end

  defp person_models(models, filter, ctx) do
    Enum.map(
      models,
      &%{
        key: &1.model,
        label: &1.model || "—",
        value: &1.cost_usd,
        tokens: Charts.input_output_total(&1[:total_input_tokens], &1[:output_tokens]),
        requests: &1.requests,
        unpriced_count: &1[:unpriced],
        drill: model_href(&1.model, filter, ctx)
      }
    )
  end

  defp archetype_rows(archetypes, filter, ctx) do
    Enum.map(
      archetypes,
      &%{
        key: &1.archetype,
        label: IxwayWeb.Terms.label(:archetype, &1.archetype),
        value: &1.sessions,
        cost_usd: &1.cost_usd,
        drill: archetype_href(&1.archetype, filter, ctx)
      }
    )
  end

  defp archetype_href(archetype, filter, ctx),
    do:
      Drill.to(
        {:sessions, Filter.put(%{filter | entity: :sessions}, {:archetype, :eq, archetype})},
        ctx
      )

  defp model_href(nil, _filter, _ctx), do: nil

  defp model_href(model, filter, ctx),
    do: Drill.to({:requests, Filter.put(filter, {:model, :eq, model})}, ctx)

  defp session_key(%{id: id}) when is_binary(id), do: id
  defp session_key(%{asserted_key: key}), do: dom_id(key)

  attr :principal, :any, required: true
  attr :ctx, :map, required: true

  defp owner(assigns) do
    ~H"""
    <span :if={@principal.owner_principal_id} id="workforce-owner">
      Owned by
      <.link navigate={Drill.to({:principal, @principal.owner_principal_id}, @ctx)} class="link">
        {owner_name(@principal.owner_principal_id)}
      </.link>
    </span>
    <span :if={is_nil(@principal.owner_principal_id)} class="text-base-content/60">
      No owning person recorded
    </span>
    """
  end

  # One lookup for the one agent page that has an owner; the roster is a
  # few hundred rows.
  defp owner_name(id) do
    case Org.get_principal(id) do
      {:ok, principal} -> principal.display_name
      {:error, :not_found} -> "a retired principal"
    end
  end

  attr :composite, :string, required: true

  defp identity(assigns) do
    assigns = assign(assigns, :parts, Org.parse_identity(assigns.composite))

    ~H"""
    <span :if={@parts.key_id} class="mr-2">key {String.slice(@parts.key_id, 0, 8)}</span>
    <span :if={@parts.account_uuid} class="mr-2">account {@parts.account_uuid}</span>
    <span :if={@parts.asserted_user} class="mr-2">user {@parts.asserted_user}</span>
    <span :if={@parts.application} class="mr-2">application {@parts.application}</span>
    <span :if={@composite == Spend.blank_identity()} class="text-base-content/60">
      no identity at all
    </span>
    """
  end

  attr :activity, :list, required: true
  attr :residual, :map, required: true
  attr :sessions, :map, required: true
  attr :products, :map, required: true
  attr :debt, :any, required: true
  attr :scope_filter, Filter, required: true
  attr :ctx, :map, required: true

  # What the scope's money bought, one line inside the lead panel (Waste is
  # the KPI row's). The full panels belong to the pages that own them;
  # each figure drills there carrying this node and window.
  @doc "Reports activity, session and work product totals for the selected scope."
  @spec summaries(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def summaries(assigns) do
    assigns =
      assigns
      |> assign(:top, top_activity(assigns.activity, assigns.residual))
      |> assign(:shapes, length(assigns.sessions.archetypes))
      |> assign(:session_total, Enum.sum_by(assigns.sessions.archetypes, & &1.sessions))
      |> assign(:insights_href, insights_href(assigns.scope_filter, assigns.ctx))

    ~H"""
    <div
      id="workforce-summaries"
      class="flex flex-wrap items-baseline gap-x-6 gap-y-1 border-t border-base-300 px-4 py-3 text-sm"
    >
      <.link
        id="workforce-summary-debt"
        navigate={Drill.to({:debt, @scope_filter}, @ctx)}
        class="link link-hover"
      >
        <span class="text-base-content/60">Recurring</span>
        <span :if={@debt && @debt.available?} class="font-medium">
          {length(@debt.recommendations)}
        </span>
        <span :if={is_nil(@debt) or not @debt.available?}>—</span>
      </.link>
      <.link id="workforce-summary-purpose" navigate={@insights_href} class="link link-hover">
        <span class="text-base-content/60">Top purpose</span>
        <span :if={@top} id="workforce-summary-purpose-top" class="font-medium">
          <.term axis={:activity} value={@top.activity} />
          <.money amount={@top.cost_usd} unpriced_count={@top.unpriced} />
        </span>
        <span :if={is_nil(@top)}>—</span>
      </.link>
      <.link id="workforce-summary-archetypes" navigate={@insights_href} class="link link-hover">
        <span class="text-base-content/60">Shapes</span>
        <span :if={@session_total > 0} class="font-medium">{@shapes}</span>
        <span :if={@session_total == 0}>—</span>
      </.link>
      <.outputs_tile products={@products} scope_filter={@scope_filter} ctx={@ctx} />
    </div>
    """
  end

  # The largest labeled activity, residual rows aside: they are what no turn
  # could be placed on, not something the scope did.
  defp top_activity(activity, residual) do
    activity
    |> Enum.reject(&(&1.activity in [residual.overhead, residual.unplaced]))
    |> List.first()
  end

  # `/insights` over this node and window. The Purpose page reads sessions,
  # so the scope's clauses are carried onto that entity.
  defp insights_href(%Filter{} = scope_filter, ctx) do
    scope_filter
    |> Filter.clauses()
    |> Enum.reduce(Filter.new(:sessions), &Filter.put(&2, &1))
    |> then(&%{&1 | time_range: window_range(ctx.window)})
    |> then(&Drill.to({:insights, &1}, ctx))
  end

  defp window_range(%{window: _} = range), do: range
  defp window_range(_none), do: nil

  @onboard_rows 8

  attr :adoption, :map, required: true
  attr :gate, Gate, required: true
  attr :ctx, :map, required: true

  @doc "Shows adoption and onboarding for visible members."
  @spec adoption_panel(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def adoption_panel(assigns) do
    pending = assigns.adoption.not_onboarded
    {head, rest} = Enum.split(pending, @onboard_rows)

    assigns =
      assigns
      |> assign(:head, head)
      |> assign(:rest, rest)
      |> assign(:onboarded, assigns.adoption.members - length(pending))
      |> assign(:persons?, Gate.persons_allowed?(assigns.gate))

    ~H"""
    <.panel id="workforce-adoption-panel" title="Adoption" subtitle="Active this window">
      <:info :if={not @adoption.roster_complete?} label="About adoption">
        Percentages wait until every unit here has a full member list.
        <.link
          navigate={IxwayWeb.Configure.tab_path("organization", "units")}
          class="link link-primary"
        >
          Settings › Organization
        </.link>
      </:info>
      <:info :if={@adoption.roster_complete?} label="About adoption">
        Active people against the roster of members placed in this scope.
      </:info>
      <div id="workforce-adoption" class="space-y-3 px-4 py-3">
        <div :if={@adoption.roster_complete? and @adoption.members > 0} id="workforce-adoption-stated">
          <Charts.meter
            id="workforce-adoption-percent"
            value={@onboarded}
            limit={@adoption.members}
            share
            of="active"
            unit={:count}
            label="Members active"
          />
        </div>
        <div
          :if={not @adoption.roster_complete? or @adoption.members == 0}
          id="workforce-adoption-withheld"
          class="flex flex-wrap items-baseline gap-3"
        >
          <span class="text-3xl font-bold tabular-nums">{delimit(@adoption.active)}</span>
          <span class="text-sm text-base-content/60">active</span>
          <span class="badge badge-warning badge-sm">Roster incomplete</span>
        </div>

        <div
          :if={@adoption.roster_complete? and @adoption.not_onboarded != []}
          id="workforce-not-onboarded"
        >
          <.live_component
            module={IxwayWeb.DataTable}
            id="workforce-not-onboarded-table"
            rows={@head}
            paginate={false}
            row_id={& &1.principal.id}
            row_drill={&onboard_href(&1, @persons?, @ctx)}
            sort={{:name, :asc}}
          >
            <:col :let={row} label="Not active yet" sort={&onboard_name(&1, @persons?)} field={:name}>
              {onboard_name(row, @persons?)}
            </:col>
            <:col :let={row} label="Unit" sort={& &1.unit.name} field={:unit}>
              {row.unit.name}
            </:col>
          </.live_component>
          <.disclosure
            :if={@rest != []}
            id="workforce-not-onboarded-more"
            summary={"#{length(@rest)} more"}
            class="mt-2"
          >
            <.live_component
              module={IxwayWeb.DataTable}
              id="workforce-not-onboarded-rest"
              rows={@rest}
              row_id={& &1.principal.id}
              row_drill={&onboard_href(&1, @persons?, @ctx)}
              sort={{:name, :asc}}
            >
              <:col
                :let={row}
                label="Not active yet"
                sort={&onboard_name(&1, @persons?)}
                field={:name}
              >
                {onboard_name(row, @persons?)}
              </:col>
              <:col :let={row} label="Unit" sort={& &1.unit.name} field={:unit}>
                {row.unit.name}
              </:col>
            </.live_component>
          </.disclosure>
        </div>
      </div>
    </.panel>
    """
  end

  defp onboard_name(%{principal: principal}, true), do: principal.display_name
  defp onboard_name(%{principal: principal}, false), do: principal.kind

  defp onboard_href(%{principal: principal}, true, ctx),
    do: Drill.to({:principal, principal.id}, ctx)

  defp onboard_href(_row, false, _ctx), do: nil

  # Why a table on this page is empty, and its title (`IxwayWeb.Filters.empty_reason/2`).
  defp empty_reason(filter),
    do: Filters.empty_reason(filter, elem(IxwayWeb.WorkforceLive.filter_spec(), 1))

  defp empty_title(filter, noun),
    do: Filters.empty_title(filter, elem(IxwayWeb.WorkforceLive.filter_spec(), 1), noun)
end
