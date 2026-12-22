defmodule IxwayWeb.SavingsLive do
  @moduledoc """
  Provisional savings diagnostics over the selected traffic. They are
  estimates at recorded prices, not financial documents.

  ## Why this page is shaped like a statement and not like a dashboard

  We are structurally incentivized to report large savings, so a big green
  number on its own is worth nothing. What makes it worth something is that
  every input is on the page beside it: the two totals it is the difference of,
  the rows that were excluded and why, the methodology version behind it, and
  the chain sequence ranges an auditor can point `mix ixway.verify_chain` at.

  That last one is the part a dashboard would normally omit. A statement that
  named only a period leaves an auditor re-deriving which rows it meant; naming
  the chains makes the claim checkable against a tamper-evident ledger rather
  than against our own summary of it.

  ## The filter is the URL

  The period, key, model, backend, requested model, policy source, and the
  person or org unit the requests attribute to (ADR-0065), read by
  `IxwayWeb.Filters`. One `%Filter{}` narrows the statement, its coverage
  and chains, the mechanism table and the shaping rollup alike, so a
  narrowed page is a statement over one row set and not four.

  ## The period is printed, and the statement downloads

  The window is resolved to two instants once per read, and those instants
  are on the page beside the heading — a statement that names "the last 30
  days" names a different period every time it is opened. "Download
  statement" (`IxwayWeb.SavingsExportController`) carries the same two
  instants, so the file is the statement on screen.

  ## The sidecar holdout is a conditional panel

  It compares the commercial sidecar's arm against the unguided holdout with
  the statement's own ledger arithmetic, and renders only once either arm has
  recorded a request. Nothing here assumes the sidecar is present, so an
  open-source install never sees a permanent "0 requests" box.

  ## The mechanism breakdown is walled off

  It renders in its own panel, labelled approximate, below the statement — and
  the operational total above it is never computed from it. The row partition is
  exact; naming which mechanism caused a given saving is a judgment, because a
  request can be both diverted and substituted. Mixing an approximation into a
  bill is how a defensible number stops being one.

  ## Read off the mount

  The statement is one read (`IxwayWeb.AsyncRead`), so a filter change or a
  refresh no longer blocks the page. The period bounds land with the figures:
  the period line and the download always name the statement on screen.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  import IxwayWeb.ExploreLink, only: [explore_link: 1]

  import IxwayWeb.OverviewShared,
    only: [baseline_settings_path: 0, pricing_settings_path: 0, saving_tone: 1]

  alias Ixway.Billing.Savings
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.Observe.ShapeSavings
  alias Ixway.Query.Filter
  alias IxwayWeb.{AsyncRead, Charts, DataTable, Drill, ExploreLink, Filters}
  alias IxwayWeb.{ScopeLine, Terms}

  # This page's allowlist, and how its URL is read. See `IxwayWeb.Filters`.
  # The requested model beside the resolved one, because a saving is often
  # the gap between what was asked for and what served it.
  @dims [
          :window,
          :key,
          :model,
          :backend,
          :requested_model,
          :policy_source,
          :org_unit,
          :principal
        ] ++ [:work_repository]
  @filter_opts [entity: :requests, default_window: :week]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Savings")
     |> Filters.assign_reader_dims(@dims, :requests)
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.money_presets())
     |> AsyncRead.init()}
  end

  @doc """
  The page's allowlist and codec options, for the statement download that
  reads the same URL (`IxwayWeb.SavingsExportController`) and the tab strip,
  which carries into this page only what it reads
  (`IxwayWeb.Layouts.page_tabs/1`).
  """
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> Filters.assign_reader_dims(@dims, :requests)
     |> then(&assign(&1, :filter, Filters.parse(params, &1.assigns.dims, @filter_opts)))
     |> assign(:via, Filters.via(params))
     |> assign(:requested_family, params["family"])
     |> read()}
  end

  defp authorized_handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/savings?#{Filters.to_params(params, socket.assigns.dims, @filter_opts)}"
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/savings")}

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  # The period is resolved to bounds once, here, and every figure is read
  # against the same two instants — a statement bounded per query against a
  # moving clock could name rows it does not sum. The bounds land with the
  # figures, so the period line and the download always name the read on
  # screen, including while a refresh is still reading the next one.
  defp read(socket) do
    filter = socket.assigns.filter
    now = DateTime.utc_now()
    {from, to} = Filter.time_bounds(filter, now)
    to = to || now

    AsyncRead.start(socket, fn -> figures(filter, from, to) end)
  end

  defp figures(filter, from, to) do
    shaping = ShapeSavings.rollup(from, :family, filter: filter)

    %{
      from: from,
      to: to,
      statement: Savings.statement(from, to, filter: filter),
      mechanisms: Savings.mechanisms(from, to, filter: filter),
      shaping: shaping,
      unobserved_families: Ixway.Shape.family_names() -- Enum.map(shaping, & &1.value),
      holdout: Savings.holdout_comparison(from, to, filter: filter)
    }
  end

  # The statement over the two instants this read resolved, not over the
  # window's name: the file is the figures on screen.
  defp statement_href(filter, from, to) do
    bounded = %{filter | time_range: %{window: nil, from: from, to: to}}
    ~p"/savings/statement.csv?#{Filters.encode(bounded, @filter_opts)}"
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:savings}
      filter={@filter}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="Savings"
          scope={
            ScopeLine.read(@filter, {assigns[:statement] && @statement.requests, "request"}, @read_at)
          }
          ask={%{page: "Savings", window: Filters.window_short(@filter)}}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:info label="About savings">
            Baseline cost minus spend, per request, summed over the window, and everything that
            went into it. A provisional estimate at the prices each request recorded.
          </:info>
        </.page_heading>

        <div class="flex items-center gap-2">
          <.link
            id="savings-reconcile"
            navigate={~p"/spend/reconcile"}
            class="btn btn-sm btn-ghost"
          >
            <.icon name="hero-scale" class="size-4" /> Reconcile invoice
          </.link>
          <a
            :if={@read_at && Ixway.Access.allowed?(@current_scope, :export_aggregate)}
            id="savings-download"
            href={statement_href(@filter, @from, @to)}
            class="btn btn-sm btn-ghost"
            download
          >
            <.icon name="hero-arrow-down-tray" class="size-4" /> Download statement
          </a>
          <AsyncRead.status id="savings" loading={@loading?} label="the savings statement" />
        </div>
      </div>
      <Layouts.page_tabs active={:savings} filter={@filter} />

      <.filter_bar
        primary={[:requested_model, :model, :backend, :principal, :org_unit]}
        id="savings-filters"
        dims={@dims}
        filter={@filter}
        opts={@filter_opts}
        options={@options}
        presets={@presets}
      />

      <%!--
        A narrowed statement is still a statement: every figure below,
        the coverage and the chains included, is the chips' slice.
      --%>
      <.scope_banner
        filter={@filter}
        opts={@filter_opts}
        via={@via}
        clear={~p"/savings"}
        options={@options}
      />

      <AsyncRead.failed id="savings-failed" failed={@failed} label="the savings statement" />

      <%!--
        Figures wait on a landed read, not on `@loading?`: a refresh keeps the
        last statement on screen, and only a page that has read nothing shows
        nothing.
      --%>
      <div
        :if={is_nil(@read_at) and !@failed}
        id="savings-skeleton"
        class="space-y-2"
        role="status"
      >
        <span class="sr-only">Loading the savings statement…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
        <span class="ix-skel"></span>
      </div>
      <div :if={@read_at && @loading?} class="ix-pending-bar" role="status">
        <span class="sr-only">Refreshing</span>
      </div>

      <div :if={@read_at} id="savings-figures" class="space-y-6">
        <div
          :if={@statement.gross_saving_usd == nil}
          id="savings-nothing-measured"
          class="alert alert-info alert-soft text-sm"
        >
          <.icon name="hero-information-circle" class="size-4 shrink-0" />
          <span>
            Savings are unavailable for this selection. Measuring savings requires a price for the
            served model and its baseline. See coverage below, or review
            <.link navigate={pricing_settings_path()} class="link">Model Pricing › Prices</.link>
            and <.link navigate={baseline_settings_path()} class="link">Model Pricing › Baseline</.link>.
          </span>
        </div>

        <%!--
          Three fixed tiles, in a fixed order with fixed names, so the row never
          changes shape between windows: Saved (the hero),
          Saved net of gateway use, Saved after the zero floor. Each is a figure over
          the rows with a saving on both sides, so each opens that list under this
          page's chips. The later two always show, and say in their hint
          when they equal the one before: a period that cost more than its baseline
          floors at zero, and a floored figure shown alone would hide that loss from
          the one person who needs to act on it. Baseline cost and Spend are the
          first and last bars of the waterfall beneath, not tiles.
        --%>
        <div :if={@statement.gross_saving_usd != nil} class="ix-stats">
          <.stat
            id="savings-gross"
            href={billable_href(@filter)}
            label={Terms.measure(:saved)}
            basis={:measured}
            icon="hero-arrow-trending-down"
            tone={:hero}
            hint={gross_hint(@statement)}
          >
            <.money compact amount={@statement.gross_saving_usd} />
            <:info label="About saved">
              Baseline cost minus spend, over customer requests priced on both sides, at the prices
              each request recorded. Negative when the traffic cost more than its baseline.
            </:info>
          </.stat>
          <%!-- Unknown when any gateway request is unpriced, and then it shows the dash. --%>
          <.stat
            id="savings-net"
            href={billable_href(@filter)}
            label="Saved, net of gateway use"
            basis={:measured}
            icon="hero-minus-circle"
            tone={saving_tone(@statement.net_saving_usd)}
            hint={net_hint(@statement)}
          >
            <.money compact amount={@statement.net_saving_usd} />
            <:info label="About saved, net of gateway use">
              Saved, minus what Ixway's own requests cost, such as labeling and classification
              (ADR-0009's netting). Not floored, so it can be negative. Unknown when any of those
              requests is unpriced.
            </:info>
          </.stat>
          <.stat
            id="savings-billable"
            href={billable_href(@filter)}
            label="Saved, after the zero floor"
            basis={:measured}
            icon="hero-scale"
            hint={billable_hint(@statement)}
          >
            <.money compact amount={@statement.billable_saving_usd} />
            <:info label="About saved, after the zero floor">
              Saved, net of gateway use, with a negative period counted as zero. Any loss stays
              visible in the tile before it.
            </:info>
          </.stat>
          <.stat
            id="savings-baseline"
            href={billable_href(@filter)}
            label="Baseline cost"
            icon="hero-arrow-up-right"
          >
            <.money compact amount={@statement.baseline_cost_usd} />
            <:info label="About baseline cost">
              What this traffic would have cost at its baseline: by default the model each
              request asked for, else the declared model.
            </:info>
          </.stat>
          <.stat
            id="savings-actual"
            href={billable_href(@filter)}
            label={"#{Terms.measure(:spend)}, statement rows"}
            icon="hero-banknotes"
          >
            <.money compact amount={@statement.actual_cost_usd} />
            <:info label="About spend, statement rows">
              What the same requests cost: customer requests priced on both sides. Spend elsewhere
              counts every request in scope, so it is usually larger.
            </:info>
          </.stat>
        </div>

        <.panel
          :if={@mechanisms.rows != []}
          viz="savings-mechanisms-viz"
          id="savings-mechanisms-panel"
          title="Baseline to spend"
          subtitle="By apparent mechanism"
        >
          <:info label="About the mechanisms">
            Diagnostic only — approximate, and never what the invoice is computed from. The row
            partition is exact — every priced customer request appears once. The <em>naming</em>
            is the approximation: a request served by local hardware on a different model is both
            a diversion and a substitution, and it is counted as a diversion. That judgment is why
            this never sums into the bill.
          </:info>
          <.viz
            panel_toggle
            id="savings-mechanisms-viz"
            title="Baseline cost to spend"
          >
            <:chart>
              <Charts.baseline_waterfall
                :if={@statement.baseline_cost_usd}
                id="savings-waterfall"
                baseline={%{label: "Baseline", value: @statement.baseline_cost_usd}}
                steps={mechanism_steps(@mechanisms.rows, @filter)}
                result="Spend"
                unit={:usd}
                label="Baseline cost, less the saving of each apparent mechanism, arriving at spend"
              />
              <p :if={is_nil(@statement.baseline_cost_usd)} class="p-4 text-sm text-base-content/60">
                —
              </p>
            </:chart>
            <:table>
              <%!--
                The ledger's `mechanism` dimension is this table's CASE, so a
                row opens exactly the requests it counted — the customer's
                traffic with a saving, under this page's chips.
              --%>
              <.live_component
                module={DataTable}
                id="savings-mechanisms"
                rows={@mechanisms.rows}
                row_id={& &1.mechanism}
                row_drill={&mechanism_href(@filter, &1.mechanism)}
                sort={{:saving_usd, :desc}}
              >
                <:col :let={row} label="Mechanism" sort={&label(&1.mechanism)} field={:mechanism}>
                  <span class="font-medium">{label(row.mechanism)}</span>
                </:col>
                <:col :let={row} label="Requests" sort={:requests} align="right" class="is-num">
                  {delimit(row.requests)}
                </:col>
                <:col :let={row} label={Terms.measure(:saved)} sort={:saving_usd} align="right">
                  <.money amount={row.saving_usd} />
                </:col>
              </.live_component>
            </:table>
          </.viz>
        </.panel>

        <.panel title="Coverage" subtitle="Requests behind the number">
          <:info label="About coverage">
            Which requests are behind the number, and which are not.
          </:info>
          <:actions>
            <%!--
            The statement's rows by model in Explore, over this period and
            chips: the planner adds the count each sum left out.
          --%>
            <.explore_link
              id="savings-explore"
              filter={@filter}
              spec={
                ExploreLink.spec(
                  @filter,
                  ["model"],
                  [
                    %{"sum" => "saving_usd"},
                    %{"sum" => "baseline_cost_usd"},
                    %{"count" => true}
                  ],
                  %{"order_by" => [%{"sum_saving_usd" => "desc"}]}
                )
              }
            />
          </:actions>
          <div class="overflow-x-auto">
            <%!--
            Each row is a predicate over the ledger; the ones `/requests` can
            spell (the window, an unpriced actual, a saving on both sides,
            the self-traffic classes) drill to it under this page's chips.
            The others — an unpriced baseline, an undeclared one — are
            columns the ledger page cannot filter by yet, and their cell
            says so rather than landing on the whole population.
          --%>
            <%!-- sort: none — a fixed partition of the window, in accounting order --%>
            <table id="savings-coverage" class="table table-sm">
              <tbody>
                <tr id="savings-coverage-requests">
                  <td class="font-medium">
                    Requests in period
                    <.info label="About this row">Everything settled in the window</.info>
                  </td>
                  <td class="text-right tabular-nums">{delimit(@statement.requests)}</td>
                  <td class="text-right">
                    <.drill
                      id="savings-coverage-requests-drill"
                      href={requests_href(@filter, [])}
                      kind={:scope}
                      label="Requests in the period"
                    />
                  </td>
                </tr>
                <tr id="savings-coverage-billable">
                  <td class="font-medium">
                    Priced customer requests
                    <.info label="About this row">
                      Both sides priced — the only rows the total sums
                    </.info>
                  </td>
                  <td class="text-right tabular-nums">{delimit(@statement.billable_requests)}</td>
                  <td class="text-right">
                    <.drill
                      id="savings-coverage-billable-drill"
                      href={billable_href(@filter)}
                      kind={:scope}
                      label="The requests with a saving on both sides"
                    />
                  </td>
                </tr>
                <tr id="savings-coverage-unpriced-actual">
                  <td class="pl-8 text-base-content/70">
                    Excluded: unpriced actual
                    <.info label="About this row">
                      No price for what was actually served, including a local model with no declared token rate when the local pricing policy leaves it unpriced
                    </.info>
                  </td>
                  <td class="text-right tabular-nums">
                    {delimit(@statement.coverage.unpriced_actual)}
                  </td>
                  <td class="text-right">
                    <.drill
                      id="savings-coverage-unpriced-actual-drill"
                      href={requests_href(@filter, [{:unpriced, :eq, true}])}
                      kind={:scope}
                      label="Unpriced requests in the period"
                    />
                  </td>
                </tr>
                <tr
                  :if={Map.get(@statement.coverage, :policy_zero_actual, 0) > 0}
                  id="savings-coverage-policy-zero"
                >
                  <td class="pl-8 text-base-content/70">
                    Excluded: $0.00 by pricing policy
                    <.info label="About this row">
                      No price was declared and the pricing policy recorded $0.00. A policy $0 is not a measured cost, so its baseline is not counted as saved.
                    </.info>
                  </td>
                  <td class="text-right tabular-nums">
                    {delimit(@statement.coverage.policy_zero_actual)}
                  </td>
                  <td class="text-right">
                    <.link
                      id="savings-coverage-policy-zero-drill"
                      navigate={pricing_settings_path()}
                      class="link link-hover text-xs"
                      title="Declare a price, or change the pricing policy. Requests cannot be listed by this yet."
                    >
                      Pricing policy
                    </.link>
                  </td>
                </tr>
                <tr
                  :if={Map.get(@statement.coverage, :estimated_actual, 0) > 0}
                  id="savings-coverage-estimated"
                >
                  <td class="pl-8 text-base-content/70">
                    Excluded: estimated API equivalent
                    <.info label="About this row">
                      No price was declared and the pricing policy estimated the cost at an API catalogue rate. An estimate is not an invoice, so no saving is claimed against it.
                    </.info>
                  </td>
                  <td class="text-right tabular-nums">
                    {delimit(@statement.coverage.estimated_actual)}
                  </td>
                  <td class="text-right">
                    <.link
                      id="savings-coverage-estimated-drill"
                      navigate={pricing_settings_path()}
                      class="link link-hover text-xs"
                      title="Declare a price, or change the pricing policy. Requests cannot be listed by this yet."
                    >
                      Pricing policy
                    </.link>
                  </td>
                </tr>
                <tr id="savings-coverage-unpriced-baseline">
                  <td class="pl-8 text-base-content/70">
                    Excluded: unpriced baseline
                    <.info label="About this row">
                      A baseline was declared and could not be priced
                    </.info>
                  </td>
                  <td class="text-right tabular-nums">
                    {delimit(@statement.coverage.unpriced_baseline)}
                  </td>
                  <td class="text-right">
                    <.link
                      id="savings-coverage-unpriced-baseline-drill"
                      navigate={pricing_settings_path()}
                      class="link link-hover text-xs"
                      title="The baseline model needs a price. Requests cannot be listed by this yet."
                    >
                      Add a price
                    </.link>
                  </td>
                </tr>
                <tr id="savings-coverage-no-baseline">
                  <td class="pl-8 text-base-content/70">
                    Excluded: no baseline declared
                    <.info label="About this row">
                      A contract gap, not a pricing one — nothing was even attempted
                    </.info>
                  </td>
                  <td class="text-right tabular-nums">
                    {delimit(@statement.coverage.no_baseline_declared)}
                  </td>
                  <td class="text-right">
                    <.link
                      id="savings-coverage-no-baseline-drill"
                      navigate={baseline_settings_path()}
                      class="link link-hover text-xs"
                      title="No model named and no baseline declared. Requests cannot be listed by this yet."
                    >
                      Declare a baseline
                    </.link>
                  </td>
                </tr>
                <tr id="savings-ixway-consumed">
                  <td class="font-medium">
                    Gateway use (Ixway's own requests)
                    <.info label="About this row">
                      Requests Ixway made for itself, such as labeling and classification. Their cost (<.money
                        amount={@statement.ixway_consumed.cost_usd}
                        unpriced_count={@statement.ixway_consumed.unpriced}
                      />) is
                      subtracted in Saved, net of gateway use; their own savings never count
                    </.info>
                  </td>
                  <td class="text-right tabular-nums">
                    {delimit(@statement.ixway_consumed.requests)}
                  </td>
                  <td class="text-right">
                    <.drill
                      id="savings-ixway-consumed-drill"
                      href={
                        requests_href(@filter, [
                          {:request_class, :in, Eligibility.self_traffic_classes()}
                        ])
                      }
                      kind={:scope}
                      label="The labeler's own requests in the period"
                    />
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </.panel>

        <%!--
        Shaping savings are measured per block and never reach the
        ledger: ADR-0009 re-prices actual usage on both legs, so a smaller
        prompt shrinks baseline and actual alike. A proof of value, shown
        with the method that produced each figure.
      --%>
        <.panel
          id="savings-shaping"
          title="Compression (request shaping)"
          subtitle="Tokens removed, by method"
        >
          <:info label="About compression">
            Tokens compression removed before the prompt went upstream, by compression method.
          </:info>
          <p
            :for={family <- @unobserved_families}
            id={"shaping-family-#{family}"}
            tabindex="-1"
            phx-mounted={family == @requested_family && JS.focus()}
            class={["px-4 py-2 text-sm", family != @requested_family && "hidden target:block"]}
          >
            No compression was recorded for <strong>{family}</strong> in this selection.
          </p>
          <div
            :if={@shaping == [] and @requested_family not in @unobserved_families}
            id="savings-shaping-empty"
          >
            <.empty_state
              reason={empty_reason(@filter)}
              title={empty_title(@filter, "compressed requests")}
            />
          </div>
          <%!-- A family row is the shaped requests one of whose blocks it folded. --%>
          <.live_component
            :if={@shaping != []}
            module={DataTable}
            id="savings-shaping-families"
            rows={@shaping}
            row_id={& &1.value}
            row_drill={&requests_href(@filter, [{:shape_family, :eq, &1.value}])}
            sort={{:tokens_saved, :desc}}
          >
            <:col :let={row} label="Method" sort={:label}>
              <%!-- `Drill.to({:shaping_family, name})` lands on this anchor. --%>
              <span
                id={"shaping-family-#{row.value}"}
                tabindex="-1"
                phx-mounted={row.value == @requested_family && JS.focus()}
                class="font-medium"
              >{row.label}</span>
            </:col>
            <:col :let={row} label="Requests" sort={:requests} align="right" class="is-num">
              {delimit(row.requests)}
            </:col>
            <:col :let={row} label="Tokens saved" sort={:tokens_saved} align="right" class="is-num">
              {delimit(row.tokens_saved)}
            </:col>
            <:col :let={row} label="Measured by" sort={&method_label/1} field={:measured_by}>
              <.basis_marker kind={method_kind(row)} label={method_label(row)} />
            </:col>
            <:col
              :let={row}
              label={"#{Terms.measure(:saved)}, estimated"}
              sort={:usd_saved}
              align="right"
            >
              <.money amount={row.usd_saved} estimated={method_kind(row) != :measured} />
              <span :if={row.unpriced_blocks > 0} class="text-xs text-warning">
                ({delimit(row.unpriced_blocks)} of {delimit(row.blocks)} blocks unpriced)
              </span>
            </:col>
          </.live_component>

          <p id="savings-shaping-disclaimer" class="mt-3 text-xs text-base-content/60">
            Diagnostics, not invoice lines: nothing here enters the statement above. <em>Measured</em>
            figures come from the provider's <code>count_tokens</code>
            (opt-in: <code>measure_savings</code>); <em>estimated</em>
            ones from a characters-per-token estimate, ±15% on JSON-heavy blocks. Dollars are tier-aware where the
            frozen floor placed each block, and approximate where it could not.
          </p>
        </.panel>
        <%!--
          Both arms, same ledger arithmetic. The panel appears only once
          either arm has recorded a request.
        --%>
        <.panel
          :if={holdout_data?(@holdout)}
          id="savings-holdout"
          title="Sidecar holdout"
          subtitle="Both arms, same ledger arithmetic"
        >
          <:info label="About the sidecar holdout">
            Incremental savings computed with the same ledger arithmetic in both arms.
          </:info>
          <div
            :if={@holdout.state == :insufficient_data}
            id="savings-holdout-insufficient"
            class="alert alert-warning alert-soft text-sm"
          >
            Both session-hashed arms need priced baseline and actual cost before an incremental
            saving can be computed. Sidecar: {delimit(@holdout.sidecar.requests)} requests;
            holdout: {delimit(@holdout.holdout.requests)}.
          </div>
          <div :if={@holdout.state == :ready} id="savings-holdout-ready" class="space-y-4">
            <div class="ix-stats">
              <%!-- drill: none — a normalized rate over two session-hashed arms, not a list --%>
              <.stat
                id="savings-holdout-incremental"
                label="Incremental sidecar saving"
                tone={saving_tone(@holdout.incremental_saving_usd)}
                hint="Normalized to the sidecar arm's baseline spend"
              >
                <.money amount={@holdout.incremental_saving_usd} />
              </.stat>
            </div>
            <div class="grid grid-cols-2 gap-3 text-sm">
              <div>
                <p class="font-medium">Sidecar</p><p>
                  {delimit(@holdout.sidecar.sessions)} sessions · {percent(
                    @holdout.sidecar_saving_rate
                  )}
                </p>
              </div>
              <div>
                <p class="font-medium">Unguided holdout</p><p>
                  {delimit(@holdout.holdout.sessions)} sessions · {percent(
                    @holdout.holdout_saving_rate
                  )}
                </p>
              </div>
            </div>
          </div>
        </.panel>
        <details id="savings-ledger-evidence" class="ix-details">
          <summary>Ledger evidence</summary>
          <div class="block">
            <.panel title="Ledger evidence" subtitle="Rows this statement covers">
              <:info label="About ledger evidence">
                The exact ledger rows this statement covers, and the methodology that produced it. The
                deployment's operator can check these ranges against the tamper-evident ledger. A
                methodology correction re-derives history rather than mutating it, which is why the
                version is recorded per row rather than assumed to be current.
              </:info>
              <%!-- A chain is a request list; the ledger narrowed to it is the rest of the chain. --%>
              <.live_component
                module={DataTable}
                id="savings-chains"
                rows={@statement.chains}
                row_id={& &1.chain_id}
                row_drill={&requests_href(@filter, [{:chain, :eq, &1.chain_id}])}
              >
                <:col :let={chain} label="Chain" sort={:chain_id} class="font-mono text-xs">
                  {chain.chain_id}
                </:col>
                <:col :let={chain} label="From seq" sort={:from_seq} align="right" class="is-num">
                  {chain.from_seq}
                </:col>
                <:col :let={chain} label="To seq" sort={:to_seq} align="right" class="is-num">
                  {chain.to_seq}
                </:col>
                <:col :let={chain} label="Rows" sort={:rows} align="right" class="is-num">
                  {delimit(chain.rows)}
                </:col>
              </.live_component>

              <div class="mt-3 flex flex-wrap items-center gap-2 text-xs text-base-content/60">
                <span>Methodology</span>
                <span
                  :for={{version, count} <- @statement.methodology_versions}
                  class="badge badge-ghost badge-sm"
                >
                  v{version} — {delimit(count)} rows
                </span>
                <span :if={@statement.methodology_versions == %{}} class="text-base-content/60">
                  none recorded
                </span>
              </div>

              <div
                :if={@statement.baseline_bases != %{}}
                id="savings-bases"
                class="mt-2 flex flex-wrap items-center gap-2 text-xs text-base-content/60"
              >
                <span>Priced against</span>
                <span
                  :for={{basis, count} <- Enum.sort(@statement.baseline_bases)}
                  id={"savings-basis-#{basis}"}
                  class="badge badge-ghost badge-sm"
                >
                  {basis_label(basis)} — {delimit(count)} rows
                </span>
              </div>

              <details id="savings-verify" class="mt-1 text-xs text-base-content/60">
                <summary class="cursor-pointer">For operators</summary>
                <p class="mt-1">
                  Verify with <code phx-no-curly-interpolation>mix ixway.verify_chain</code>
                  and <code phx-no-curly-interpolation>mix ixway.audit</code>.
                </p>
              </details>
            </.panel>
          </div>
        </details>
      </div>
    </Layouts.app>
    """
  end

  defp holdout_data?(holdout), do: holdout.sidecar.requests + holdout.holdout.requests > 0

  # What each billable row was measured against (`Savings.statement/3`).
  defp basis_label("requested"), do: "the model asked for"
  defp basis_label("declared_fallback"), do: "declared fallback"
  defp basis_label("declared_override"), do: "declared model"
  defp basis_label("agreement"), do: "approved agreement"
  defp basis_label(other), do: other

  # One step per apparent mechanism, signed as a drop from the baseline. The
  # rows partition the requests the statement sums, so baseline less these
  # steps arrives at spend.
  defp mechanism_steps(rows, filter) do
    for row <- rows do
      %{
        label: label(row.mechanism),
        value: row.saving_usd && Decimal.negate(row.saving_usd),
        drill: mechanism_href(filter, row.mechanism)
      }
    end
  end

  defp method_label(%{measured_tokens: 0}), do: "estimated"
  defp method_label(%{estimated_tokens: 0}), do: "measured"

  defp method_label(row),
    do:
      "mixed — #{delimit(row.measured_tokens)} measured, #{delimit(row.estimated_tokens)} estimated"

  defp method_kind(%{measured_tokens: 0}), do: :estimated
  defp method_kind(%{estimated_tokens: 0}), do: :measured
  defp method_kind(_mixed), do: :mixed

  defp label(:local_diversion), do: "Diverted to local hardware"
  defp label(:model_substitution), do: "Routed to a different model"
  defp label(:rate_difference), do: "Same model, different rate"

  # The ledger under this page's own chips plus the row's predicate: what
  # the statement summed, listed. A chip `/requests` cannot apply arrives
  # as an ignored one rather than being dropped (R5).
  defp requests_href(filter, leaves) do
    Drill.to({:requests, Enum.reduce(leaves, filter, &Filter.put(&2, &1))}, %{via: :savings})
  end

  # The rows the statement sums: a saving on both sides, which is what
  # `saving_usd` being present means (ADR-0009 — either side unpriced
  # leaves it null), in the customer's traffic.
  defp gross_hint(%{gross_saving_usd: %Decimal{} = gross}) do
    if Decimal.negative?(gross), do: "A loss: cost more than its baseline"
  end

  defp gross_hint(_statement), do: nil

  defp net_hint(%{ixway_consumed: %{requests: 0}}), do: "No gateway use to subtract"

  defp net_hint(statement) do
    if same_amount?(statement.net_saving_usd, statement.gross_saving_usd),
      do: "Same as Saved"
  end

  defp billable_hint(statement) do
    if same_amount?(statement.billable_saving_usd, statement.net_saving_usd),
      do: "No zero floor applied",
      else: "A loss counted as zero"
  end

  defp same_amount?(nil, nil), do: true
  defp same_amount?(%Decimal{} = a, %Decimal{} = b), do: Decimal.equal?(a, b)
  defp same_amount?(_a, _b), do: false

  defp billable_href(filter) do
    requests_href(filter, [
      {:saving_usd, :exists, true},
      {:request_class, :nin, Eligibility.self_traffic_classes()}
    ])
  end

  defp mechanism_href(filter, mechanism) do
    requests_href(filter, [
      {:mechanism, :eq, Atom.to_string(mechanism)},
      {:request_class, :nin, Eligibility.self_traffic_classes()}
    ])
  end

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end

  # Why a table on this page is empty, and its title (`IxwayWeb.Filters.empty_reason/2`).
  defp empty_reason(filter), do: Filters.empty_reason(filter, @filter_opts)
  defp empty_title(filter, noun), do: Filters.empty_title(filter, @filter_opts, noun)
end
