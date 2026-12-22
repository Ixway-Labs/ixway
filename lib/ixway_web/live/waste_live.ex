defmodule IxwayWeb.WasteLive do
  @moduledoc """
  Where the money went that did not have to.

  The headline is **billed = attributable + replay cost**; replay alone is a
  token count with no price on it. This page is the price.

  ## Why the arithmetic is on the page

  The identity is rendered rather than assumed, because "97% of your spend is
  waste" is a claim nobody should accept from a dashboard that will not show
  its working. Every figure here is a named part of a partition that already
  held (`Ixway.Observe.Waste`), and the page states the partition so a reader
  can check that the parts add up rather than taking it on faith.

  ## The filter is the URL

  Window, key, model, backend, class, cache-miss class, prefix break, and
  the person or org unit the requests attribute to (ADR-0065), read by
  `IxwayWeb.Filters` and applied by `Waste.report/1` and
  `CacheTruth.report/1` alike, so the partition and the miss table narrow
  together. Self-traffic is shown, not defaulted away.

  ## Unpriced is loud here, not quiet

  Waste has its own coverage problem: a request whose price provenance was
  never recorded has a *known* number of wasted tokens and an *unknown* amount
  of wasted money. Any history recorded before price provenance was kept is in
  that state, so the count sits beside the total rather than in a footnote. A $0
  there would say the waste was free.

  ## Queried, not folded

  Unlike the spend page, these figures are read on demand. They are derived
  columns — written by `Ixway.Observe.Derive` after attribution — so they do
  not exist at settlement and cannot be folded from the ingest tail. A page
  that folded them would show a number that is wrong for the first few seconds
  of every request's life, which is worse than one that is a few seconds old.

  ## Cache activity: replay charged above the cache-read tier

  Replay billed at write or uncached rates is priced here. It can occur on a
  cache hit, a cold start, or a miss; only an Anthropic TTL-expiry class is
  evidence for changing a TTL. The amount is partitioned by class.
  All six rows render whether or not the window has a request in them, so an
  empty class reads as a fact about the traffic rather than a row that went
  missing.

  The figures are one read off the mount (`IxwayWeb.AsyncRead`): a filter
  change or a refresh no longer blocks the page, and nothing renders — not
  even an empty class — until a read has landed.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.ExploreLink, only: [explore_link: 1]
  import IxwayWeb.FilterComponents

  alias Ixway.Observe.{CacheTruth, Repetition, Waste}
  alias Ixway.Query.Filter

  alias IxwayWeb.{
    AccessPolicy,
    AsyncRead,
    Breakdown,
    Charts,
    DataTable,
    Drill,
    ExploreLink,
    Filters,
    Metric,
    ScopeLine,
    Terms
  }

  # This page's allowlist, and how its URL is read. See `IxwayWeb.Filters`.
  # Self-traffic is shown, not defaulted away: the labeler's own waste is
  # legitimately inspected here.
  @dims [
          :window,
          :key,
          :model,
          :backend,
          :request_class,
          :cache_miss_class,
          :prefix_break,
          :org_unit,
          :principal,
          # A session page's replay tiles land here narrowed to that session.
          :session
        ] ++ [:work_repository]
  @filter_opts [entity: :requests, default_window: :week]

  @doc """
  The page's allowlist and codec options, for Ask's page context
  (`IxwayWeb.AskContext`), which reads this page's URL the way the page does.
  """
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  # The windows are the Cost pages' shared set (`Filters.money_presets/0`).
  # No `all` among them: the partition is a scan of every row in the
  # window, and an unbounded one is a scan of the ledger.

  # Fixed display order, with the one-line gloss each class renders beside.
  # The class list itself is `CacheTruth.classes/0`; keep the two in step.
  @miss_classes [
    {"hit", "the cached prefix read back what the previous turn wrote"},
    {"cold_start", "first write of a prefix — nothing cached yet to read"},
    {"ttl_expiry", "the cached prefix expired before this turn arrived"},
    {"prefix_change", "content before a breakpoint changed since the last turn"},
    {"uncached", "no breakpoints, or the provider cached nothing"},
    {"unknown", "cache outcome cannot be inferred from reported usage"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Waste")
     |> assign(:findings_href, findings_href(socket.assigns.current_scope))
     |> Filters.assign_reader_dims(@dims, :requests)
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.money_presets())
     |> AsyncRead.init()}
  end

  # Findings carries the avoidable figure; a reader who may not open it has no link.
  defp findings_href(scope) do
    Drill.to({:efficiency, Filter.new(:requests)}, %{
      via: :waste,
      reader: AccessPolicy.link_admission(scope)
    })
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> Filters.assign_reader_dims(@dims, :requests)
     |> then(&assign(&1, :filter, Filters.parse(params, &1.assigns.dims, @filter_opts)))
     |> assign(:via, Filters.via(params))
     |> read()}
  end

  defp authorized_handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/waste?#{Filters.to_params(params, socket.assigns.dims, @filter_opts)}"
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/waste")}

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  defp read(socket) do
    filter = socket.assigns.filter
    AsyncRead.start(socket, fn -> figures(filter) end)
  end

  defp figures(filter) do
    report = Waste.report(filter)
    misses = cache_misses(filter)
    classified = Enum.sum_by(misses, & &1.requests)

    %{
      report: report,
      lead: lead_unit(report.requests, unpriced: report.unpriced),
      discarded: Waste.discarded(filter),
      repetition: Repetition.report(filter),
      cache_misses: misses,
      classified: classified,
      unclassified: report.requests - classified
    }
  end

  # One row per class in display order. The report returns a cell per
  # (class, priced/unpriced) pair; the priced and unpriced halves are summed
  # into the row and the unpriced count kept beside it, so a class whose
  # money is unknown is never shown as a class that cost nothing.
  defp cache_misses(filter) do
    by_class = filter |> CacheTruth.report() |> Enum.group_by(& &1.class)

    for {class, gloss} <- @miss_classes do
      cells = Map.get(by_class, class, [])

      %{
        class: class,
        gloss: gloss,
        requests: Enum.sum_by(cells, & &1.requests),
        unpriced: cells |> Enum.filter(& &1.unpriced) |> Enum.sum_by(& &1.requests),
        write_tokens: Enum.sum_by(cells, & &1.write_tokens),
        replay_overpay_usd: Enum.reduce(cells, nil, &add_usd(&2, &1.replay_overpay_usd))
      }
    end
  end

  defp add_usd(nil, value), do: value
  defp add_usd(total, nil), do: total
  defp add_usd(%Decimal{} = total, %Decimal{} = value), do: Decimal.add(total, value)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:waste}
      filter={@filter}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="Waste"
          scope={ScopeLine.read(@filter, {assigns[:report] && @report.requests, "request"}, @read_at)}
          ask={%{page: "Waste", window: Filters.window_short(@filter)}}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:info label="About waste">
            What was paid for and thrown away, from this deployment's own cost engine.
          </:info>
        </.page_heading>
        <p :if={@findings_href} id="waste-findings-link" class="text-sm text-muted">
          What could have been avoided is estimated per finding.
          <.link navigate={@findings_href} class="link link-primary">Findings →</.link>
        </p>

        <AsyncRead.status id="waste" loading={@loading?} label="priced waste" />
      </div>
      <Layouts.page_tabs active={:waste} filter={@filter} />

      <.filter_bar
        primary={[:model, :backend, :request_class, :principal, :org_unit]}
        id="waste-filters"
        dims={@dims}
        filter={@filter}
        opts={@filter_opts}
        options={@options}
        presets={@presets}
      />

      <.scope_banner
        filter={@filter}
        opts={@filter_opts}
        via={@via}
        clear={~p"/waste"}
        options={@options}
      />

      <AsyncRead.failed id="waste-failed" failed={@failed} label="priced waste" />

      <%!--
        Figures wait on a landed read, not on `@loading?`: a refresh keeps the
        last answer on screen, and only a page that has read nothing shows
        nothing — never a zeroed waste figure for a window nobody read.
      --%>
      <div :if={is_nil(@read_at) and !@failed} id="waste-skeleton" class="space-y-2" role="status">
        <span class="sr-only">Loading priced waste…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
        <span class="ix-skel"></span>
      </div>
      <div :if={@read_at && @loading?} class="ix-pending-bar" role="status">
        <span class="sr-only">Refreshing</span>
      </div>

      <div :if={@read_at} id="waste-figures" class="space-y-6">
        <%!--
          The coverage line goes above the numbers, not below them. A reader who
          sees "$X wasted" and only afterwards learns that most rows could not be
          priced has already formed the wrong impression.
        --%>
        <div
          :if={@report.unpriced > 0}
          id="waste-unpriced-banner"
          class="alert alert-warning alert-soft text-sm"
        >
          <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
          <span>
            {delimit(@report.unpriced)} of {delimit(@report.requests)} requests have waste the
            figures below cannot price.
            <.info label="Why waste goes unpriced">
              A request settled before the price-provenance change recorded no rates at all, an
              interrupted stream that died before its usage frame never reported how much output
              it discarded, and a request left unpriced by the pricing policy has no rate to
              price its waste at.
            </.info>
          </span>
        </div>

        <%!--
          Replay above cache-read and Discarded output live once, in the breakdown
          beneath (with their drills). When fewer than half the requests priced
          their waste, the replay share leads and Waste is a labelled subtotal.
        --%>
        <div class="ix-stats">
          <%!-- drill: none — a money total over the breakdown beneath --%>
          <.stat
            id="waste-total"
            label={if(@lead == :tokens, do: "Waste, priced subset", else: "Waste")}
            icon="hero-banknotes"
            tone={if(@lead == :tokens, do: :neutral, else: :hero)}
            hint={coverage_hint(@lead, @report)}
          >
            <.money compact amount={@report.total_usd} />
            <:note :if={parts_text(@report)}>
              <span id="waste-total-parts" class="text-xs text-base-content/60">
                {parts_text(@report)}
              </span>
            </:note>
            <:info label="About waste">
              Replay + unused tool definitions + discarded output. A request the pricing policy
              costed counts as it settled: an estimate stays an estimate, and a zero price by
              policy wastes nothing.
            </:info>
          </.stat>
          <%!-- drill: none — a ratio of two token totals, not a list --%>
          <.stat
            id="waste-replay-share"
            label="Replay share of input"
            icon="hero-arrow-path-rounded-square"
            tone={if(@lead == :tokens, do: :hero, else: :neutral)}
          >
            {percent(@report.replay_share)}
            <:info label="About replay share">Tokens re-sent that had already been sent.</:info>
          </.stat>
        </div>

        <Breakdown.breakdown
          id="waste-breakdown"
          title="Waste by cause"
          subtitle="Additive recorded spend"
          rows={waste_rows(@report, @filter)}
          unit={:usd}
          total={@report.total_usd}
          caption="waste"
          heading="Cause"
          measure="Recorded spend"
          label="Components of known waste spend"
        >
          <:info label="About waste components">
            These four parts sum to Waste. Cache misses explain replay above cache-read rate;
            repeated work is a separate token view and is not added again. Unpriced requests
            remain outside the known subtotal.
          </:info>
          <:footer>
            <p
              :if={@report.interrupted_output_unknown > 0}
              id="waste-interrupted"
              class="px-4 pb-3 text-sm text-warning"
            >
              {delimit(@report.interrupted_output_unknown)} of {delimit(@report.interrupted_requests)} interrupted requests never reported an output count. Their share is missing here.
            </p>
          </:footer>
        </Breakdown.breakdown>
        <div class="grid min-w-0 gap-4 xl:grid-cols-2">
          <.panel
            id="waste-repetition"
            title="Repeats"
            subtitle={Filters.window_short(@filter)}
          >
            <:info label="About repeated work">
              Loops and fan-out are reported separately in full on Recurring work. Matching is
              byte-exact, so zero loops is not evidence of no loops.
            </:info>
            <div class="flex flex-wrap items-center justify-between gap-3 px-4 py-3">
              <p id="waste-repetition-summary" class="text-sm tabular-nums">
                {delimit(@repetition.loops.calls + @repetition.fan_out.calls)} repeated calls ·
                <.token_count count={@repetition.loops.resent + @repetition.fan_out.resent} />
                tokens re-sent
              </p>
              <.link
                id="waste-repetition-drill"
                navigate={Drill.to({:repetition, @filter}, %{via: :waste})}
                class="link link-primary text-xs"
              >
                Repeats →
              </.link>
            </div>
          </.panel>

          <.panel
            id="waste-cache-misses"
            title="Cache misses"
            subtitle="Replay overpay by cache class"
          >
            <:info label="About cache misses">
              Replay above cache-read rate, by cache class; hits and cold starts can carry it too.
            </:info>
            <:actions>
              <.explore_link
                id="waste-cache-misses-explore"
                filter={@filter}
                spec={
                  ExploreLink.spec(
                    @filter,
                    ["cache_miss_class"],
                    [%{"count" => true}, %{"sum" => "replay_overpay_usd"}, %{"sum" => "cost_usd"}],
                    %{"order_by" => [%{"sum_replay_overpay_usd" => "desc"}]}
                  )
                }
              />
            </:actions>
            <%!-- A class is a plain column on the ledger; its row opens the ledger narrowed to it. --%>
            <.live_component
              module={DataTable}
              id="waste-cache-misses-table"
              rows={@cache_misses}
              row_id={& &1.class}
              row_drill={&requests_href(@filter, [{:cache_miss_class, :eq, &1.class}])}
            >
              <:col :let={row} label="Class" sort={:class}>
                <span class={["font-medium", row.class != "hit" && "text-warning"]}>
                  {Terms.cache_class(row.class)}
                </span>
              </:col>
              <:col :let={row} label="Requests" sort={:requests} align="right" class="is-num">
                <span class="tabular-nums">{delimit(row.requests)}</span>
              </:col>
              <:col
                :let={row}
                label={Terms.measure(:cache_write)}
                sort={:write_tokens}
                align="right"
                class="is-num"
              >
                <.token_count count={row.write_tokens} />
              </:col>
              <:col
                :let={row}
                label="Replay overpay"
                sort={:replay_overpay_usd}
                align="right"
                class="is-num"
              >
                <.money amount={row.replay_overpay_usd} unpriced_count={row.unpriced} />
              </:col>
              <:col :let={row} label="About">
                <.info label={"About #{Terms.cache_class(row.class)}"}>{row.gloss}</.info>
              </:col>
            </.live_component>
            <p id="waste-cache-misses-partition" class="mt-3 text-xs text-base-content/60">
              {delimit(@classified)} classified request(s).
              <span :if={@unclassified > 0}>
                {delimit(@unclassified)} more have no class yet (older pipeline, or not derived) and
                appear above, not here.
              </span>
            </p>
          </.panel>
        </div>
        <details id="waste-partition-detail" class="rounded-box border border-base-300">
          <summary class="cursor-pointer px-4 py-3 font-medium">Input accounting</summary>
          <.panel viz="waste-partition-viz" title="The partition" subtitle="Share of Input">
            <:info label="About the partition">
              Nothing is counted twice. Replay is what was paid to re-send context, so
              <code phx-no-curly-interpolation>billed = attributable + replay</code>
              holds by definition.
            </:info>
            <.viz
              panel_toggle
              id="waste-partition-viz"
              title="Input, by what it carried"
            >
              <:chart>
                <Charts.stacked
                  :if={@report.billed_input_tokens > 0}
                  id="waste-partition-chart"
                  x={[Terms.measure(:input)]}
                  series={partition_series(@report)}
                  unit={:tokens}
                  label="Input tokens: attributable and replay, as a share of Input"
                />
                <p :if={@report.billed_input_tokens == 0} class="p-4 text-sm text-base-content/60">
                  —
                </p>
              </:chart>
              <:table>
                <div class="overflow-x-auto">
                  <%!-- sort: none — an identity table in its fixed accounting order --%>
                  <%!-- drill: none — an identity table: each row is a component of the billed input, not an entity --%>
                  <table id="waste-partition" class="table table-sm">
                    <thead>
                      <tr>
                        <th>Component</th>
                        <th class="text-right">Tokens</th>
                        <th class="text-right">Spend</th>
                      </tr>
                    </thead>
                    <tbody>
                      <tr class="border-b-0">
                        <td class="font-medium">
                          {Terms.measure(:input)}
                          <.info label="About Input">
                            Everything the provider charged for the prompt. {Terms.measure_definition(
                              :input
                            )}
                          </.info>
                        </td>
                        <td class="text-right">
                          <.token_count count={@report.billed_input_tokens} />
                        </td>
                        <td class="text-right text-base-content/30">—</td>
                      </tr>
                      <tr>
                        <td class="pl-8 font-medium text-base-content/70">
                          ├ attributable
                          <.info label="About attributable">
                            New content this request actually introduced.
                          </.info>
                        </td>
                        <td class="text-right">
                          <.token_count count={@report.attributable_tokens} />
                        </td>
                        <td class="text-right text-base-content/30">—</td>
                      </tr>
                      <tr>
                        <td class="pl-8 font-medium">
                          └ replay
                          <.info label="About replay">
                            Context re-sent because the protocol is stateless.
                          </.info>
                        </td>
                        <td class="text-right"><.token_count count={@report.replay_tokens} /></td>
                        <td class="text-right"><.money amount={@report.replay_cost_usd} /></td>
                      </tr>
                      <tr>
                        <td class="font-medium">
                          Unused tool definitions
                          <.info label="About unused tool definitions">
                            Shipped and attributed on requests whose response called no tool — a
                            subset of <em>attributable</em>, never of replay.
                          </.info>
                        </td>
                        <td class="text-right">
                          <.token_count count={@report.unused_tool_def_tokens} />
                        </td>
                        <td class="text-right"><.money amount={@report.unused_tool_def_usd} /></td>
                      </tr>
                    </tbody>
                  </table>
                </div>
              </:table>
            </.viz>
          </.panel>
        </details>

        <.panel
          id="waste-discarded"
          title="Tokens paid for and discarded"
          subtitle="Interruptions, in tokens"
        >
          <:info label="About discarded tokens">
            The same interruptions in tokens, since cost is unknown when the client hangs up. Prompt
            tokens are a <em>cut</em> across the partition, already inside Input.
          </:info>
          <div class="overflow-x-auto">
            <%!-- sort: none — three fixed rows --%>
            <%!-- drill: none — three totals over one already-drillable set --%>
            <table id="waste-discarded-table" class="table table-sm">
              <thead>
                <tr>
                  <th>Discarded work</th>
                  <th class="text-right">Requests</th>
                  <th class="text-right">Tokens</th>
                </tr>
              </thead>
              <tbody>
                <tr>
                  <td class="font-medium">
                    {Terms.measure(:input)}, counted locally
                    <.info label="About locally counted input">
                      Counted locally from the blocks ixway stored — an estimate and a floor, never
                      a price.
                      <span :if={@discarded.prompt_uncounted > 0} class="block">
                        {delimit(@discarded.prompt_uncounted)} request(s) hold blocks the tokenizer
                        has not reached yet; their tokens are missing from this figure.
                      </span>
                    </.info>
                  </td>
                  <td class="text-right">{delimit(@discarded.requests)}</td>
                  <td class="text-right"><.token_count count={@discarded.prompt_tokens} /></td>
                </tr>
                <tr>
                  <td class="font-medium">
                    {Terms.measure(:output)}
                    <.info label="About Output">
                      Billed by the provider, and known only where the final usage arrived before
                      the disconnect.
                    </.info>
                  </td>
                  <td class="text-right">
                    {delimit(@discarded.requests - @discarded.output_unknown)}
                  </td>
                  <td class="text-right"><.token_count count={@discarded.output_tokens} /></td>
                </tr>
                <tr :if={@discarded.output_unknown > 0}>
                  <td class="font-medium text-warning">
                    Output, never counted
                    <.info label="About uncounted output">
                      The stream ended before its usage frame, so neither the tokens nor their cost
                      are known — absent from every figure above, not zero in them.
                    </.info>
                  </td>
                  <td class="text-right">{delimit(@discarded.output_unknown)}</td>
                  <td class="text-right text-base-content/30">—</td>
                </tr>
              </tbody>
            </table>
          </div>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  # The four additive components of Waste, each kept once on the page.
  defp waste_rows(report, filter) do
    [
      %{label: "Cache-served replay", value: report.replay_cached_usd},
      %{
        label: "Replay above cache-read",
        value: report.replay_overpay_usd,
        drill: requests_href(filter, [{:replay_overpay_usd, :gt, Decimal.new(0)}])
      },
      %{label: "Unused tool definitions", value: report.unused_tool_def_usd},
      %{
        label: "Discarded output",
        value: report.interrupted_output_usd,
        drill: requests_href(filter, [{:interrupted, :eq, true}])
      }
    ]
  end

  defp coverage_hint(:tokens, %{requests: requests, unpriced: unpriced}),
    do: "#{delimit(max(requests - unpriced, 0))} of #{delimit(requests)} requests priced"

  defp coverage_hint(_lead, _report), do: nil

  defp partition_series(report) do
    billed = report.billed_input_tokens
    x = Terms.measure(:input)

    for {name, tokens} <- [
          {"Attributable", report.attributable_tokens},
          {"Replay", report.replay_tokens}
        ] do
      share = percent(tokens / billed)
      %{key: "#{name} · #{share} of #{x}", points: [{x, tokens}]}
    end
  end

  # Only the state that changes how the figure reads is spelled on the tile;
  # the interrupted-request count sits behind its (i).
  # The parts of the waste total the pricing policy supplied (ADR-0300),
  # worded as Spend words them: an estimate is never billed, and $0.00 by
  # policy is a recorded choice, not a measured price.
  defp parts_text(report) do
    [
      Map.get(report, :estimated_usd) &&
        "incl. #{Metric.money(report.estimated_usd)} estimated, not billed",
      Map.get(report, :policy_zero_requests, 0) > 0 &&
        "#{delimit(report.policy_zero_requests)} at $0.00 by pricing policy"
    ]
    |> Enum.filter(&is_binary/1)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  # The ledger under this page's own chips plus the row's predicate.
  defp requests_href(filter, leaves) do
    Drill.to({:requests, Enum.reduce(leaves, filter, &Filter.put(&2, &1))}, %{via: :waste})
  end

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
