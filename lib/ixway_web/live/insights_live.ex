defmodule IxwayWeb.InsightsLive do
  @moduledoc """
  What the spend was *for* — the read side of labeling (ADR-0030's L2).

  The observation plane's other pages answer where the tokens went; this one
  answers what they bought: the purpose report (money and turns), the
  session archetypes and the keywords. The work-product ledger now lives on
  Outputs and the commonality clusters and repeated tasks on Recurring work; a
  summary line here says so, with a drill to each. Every number is a
  deterministic read over labeled rows (`Ixway.Observe.Extract.Insights`) —
  the LLM ran once per changed turn, off this path, and never runs to render
  a page.

  One honesty rule shapes the layout: extraction being off is said in a
  banner, not implied by empty panels — labels cost tokens and their absence
  is a configuration fact the operator chose (ADR-0030's consent posture).

  Queried on demand, not folded: labels are written by a background worker
  minutes after traffic, so there is nothing here the ingest tail could keep
  fresher than a page load does.

  Read off the mount, though. This page reads the whole labeled plane rather
  than a rollup, and on a real one that is seconds of work — done in `mount/3`
  it held the LiveView join open until the client gave up and showed the
  reconnect banner. The read is a `start_async` task now: the join returns on
  an empty page, the panels arrive when the plane has been read, and a refresh
  leaves the previous answer on screen while the next one is fetched.

  ## The scope (ADR-0064 P3-A)

  The page's scope is its URL, read by `IxwayWeb.Filters` over the
  `:sessions` vocabulary: a window (all time by default — every table here
  was always all-time), the turn labels (activity, domain, keyword, tool,
  product kind), the session labels (archetype, outcome), and key, model,
  person and unit. Every panel's reader takes the same `%Filter{}`; the
  turn-grain panels narrow through `Ixway.Observe.Extract.Insights.turn_scope/1`
  and the spend-shaped ones through the request that served each turn, so
  one chip means one thing on every panel. The coverage line says when the
  page is narrowed, and every drill carries the scope along.

  There is no default chip hiding ixway's own traffic here, unlike
  `/sessions`: these readers already exclude it structurally
  (`Ixway.Observe.Extract.Eligibility`), so the chip would be inert.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.ExploreLink, only: [explore_link: 1]
  import IxwayWeb.FilterComponents

  alias Ixway.Observe.Extract.Insights
  alias Ixway.Observe.Ledger
  alias Ixway.Query.Filter
  alias IxwayWeb.{Breakdown, Charts, Drill, ExploreLink, Filters, Labeling, Terms}
  alias IxwayWeb.ScopeLine

  # This page's allowlist, and how its URL is read. See `IxwayWeb.Filters`.
  @dims [
          :window,
          :activity,
          :domain,
          :archetype,
          :outcome,
          :keyword,
          :tool,
          :kind,
          :key,
          :model,
          :backend,
          :request_class,
          :user,
          :org_unit,
          :principal
        ] ++ [:work_repository]
  # A week by default: all time reads the whole labeled plane, which is slow on
  # a busy install. A drill from a count still lands on the population the
  # count was over, because the drill carries the window it was read under, and
  # `?window=all` is the whole plane.
  #
  @filter_opts [entity: :sessions, default_window: :week]

  @doc """
  The page's allowlist and codec options, for a reader that parses its URL
  the way it does — the tab strip, which carries into this page only what
  it reads (`IxwayWeb.Layouts.page_tabs/1`).
  """
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  # An open vocabulary has a long flat tail; ten is where the bars stop
  # telling a reader anything they did not already see.
  @keyword_bars 10

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Purpose")
      |> Filters.assign_reader_dims(@dims, :sessions)
      |> assign(:filter_opts, @filter_opts)
      |> assign(:measure, :money)
      # A configuration fact, not a query — it answers immediately, so the
      # "labeling is off" banner never waits behind the read it explains.
      |> assign(:labeling, Labeling.state())
      |> assign(:read_at, nil)
      |> assign(:landed, MapSet.new())
      |> assign(:pending, MapSet.new())
      |> assign(:failed, nil)
      |> assign(:spend, %{cost_usd: nil, requests: 0, unpriced: 0})
      |> assign(
        :spend_open?,
        IxwayWeb.AccessPolicy.allowed?(IxwayWeb.SpendLive, socket.assigns.current_scope)
      )
      |> assign(
        :turns_open?,
        IxwayWeb.AccessPolicy.allowed?(IxwayWeb.TurnLive.Index, socket.assigns.current_scope)
      )
      |> assign(:ledger, %{counts: [], recent: [], total: 0, unanchored: 0, matching: 0})
      |> assign(:product_total, 0)
      |> assign(:turn_bars, [])
      |> assign(:mix, [])
      |> assign(:keywords, [])
      |> assign(:purpose_spend, [])
      |> assign(:activity_colors, %{})
      |> assign(:archetypes, [])
      |> assign(:org_coverage, %{
        sessions: 0,
        summarized_sessions: 0,
        turns: 0,
        labeled_turns: 0,
        models: [],
        taxonomies: []
      })

    {:ok, assign(socket, :loading?, true)}
  end

  # Each panel shows its skeleton until its own data lands, so the slowest
  # panel holds back only itself. Reads run in two lanes, each lane's reads
  # one after another: the above-the-fold numbers first, then the shape
  # panels. The recurrence and cluster reads that made a third lane live on
  # Recurring work now. Lanes, not one task per panel, because
  # concurrent full-plane reads starve the connection pool the gateway's
  # writer shares.
  @lanes ~w(top shape)a

  # The dead render paints the skeleton rather than reading anything: the
  # HTTP response is not the place to spend seconds on a page the client is
  # about to mount properly. The scope is read here, on every patch.
  @impl true
  def handle_params(params, _uri, socket) do
    socket = Filters.assign_reader_dims(socket, @dims, :sessions)
    filter = Filters.parse(params, socket.assigns.dims, @filter_opts)

    socket =
      socket
      |> assign(:filter, filter)
      |> assign(:params, params)
      |> assign(:explore, %{archetypes: archetypes_link(filter), mix: mix_link(filter)})
      |> assign(:via, Filters.via(params))
      # Window-scoped facet counts for the key and model controls.
      |> assign(:counts, Ledger.facet_counts(filter, [:key, :model]))

    {:noreply, if(connected?(socket), do: read(socket), else: socket)}
  end

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  defp authorized_handle_event("measure", %{"measure" => measure}, socket)
       when measure in ~w(money turns),
       do: {:noreply, assign(socket, :measure, String.to_existing_atom(measure))}

  defp authorized_handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/insights?#{Filters.to_params(params, socket.assigns.dims, @filter_opts)}"
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/insights")}

  @impl true
  def handle_async(lane, {:ok, {panels, results}}, socket) when lane in @lanes do
    {:noreply,
     socket
     |> assign(results)
     |> assign(:read_at, DateTime.utc_now())
     |> update(:landed, &Enum.into(panels, &1))
     |> settle(lane)}
  end

  # A task a newer read replaced says nothing about the new one.
  def handle_async(_panel, {:exit, {:shutdown, :cancel}}, socket), do: {:noreply, socket}

  def handle_async(lane, {:exit, reason}, socket) when lane in @lanes do
    {:noreply, socket |> assign(:failed, reason) |> settle(lane)}
  end

  defp settle(socket, lane) do
    pending = MapSet.delete(socket.assigns.pending, lane)
    socket |> assign(:pending, pending) |> assign(:loading?, MapSet.size(pending) > 0)
  end

  defp read(socket) do
    filter = socket.assigns.filter
    scope = [filter: filter]

    reads = [
      coverage: fn -> %{org_coverage: Insights.org_coverage(scope)} end,
      money: fn ->
        purpose_spend = Insights.purpose_spend(scope)

        %{
          spend: Insights.spend_summary(scope),
          purpose_spend: purpose_spend,
          activity_colors: activity_colors(purpose_spend)
        }
      end,
      # Counts only: the rows are the Outputs page's to list.
      ledger: fn ->
        ledger = Insights.product_ledger(filter: filter, limit: 0)
        %{ledger: ledger, product_total: ledger.total}
      end,
      mix: fn ->
        figures = Insights.label_mix(scope)

        %{figures | keywords: Enum.take(figures.keywords, @keyword_bars)}
        |> Map.put(:turn_bars, turns_by_activity(figures.mix))
      end,
      archetypes: fn -> %{archetypes: Insights.archetype_spend(scope)} end
    ]

    lanes = [
      top: [:coverage, :money, :ledger],
      shape: [:mix, :archetypes]
    ]

    socket =
      socket
      |> assign(:loading?, true)
      |> assign(:failed, nil)
      |> assign(:pending, MapSet.new(Keyword.keys(lanes)))

    # A lane lands its panels together, but their reads are independent: run
    # them side by side rather than adding each one's time to the lane's.
    Enum.reduce(lanes, socket, fn {lane, panels}, socket ->
      start_async(socket, lane, fn -> {panels, read_panels(panels, reads)} end)
    end)
  end

  defp read_panels(panels, reads) do
    panels
    |> Task.async_stream(&Keyword.fetch!(reads, &1).(), timeout: :infinity)
    |> Enum.reduce(%{}, fn {:ok, read}, acc -> Map.merge(acc, read) end)
  end

  defp landed?(landed, panel), do: MapSet.member?(landed, panel)

  # What a panel shows until its own data arrives.
  attr :id, :string, required: true
  attr :title, :string, required: true

  defp panel_skeleton(assigns) do
    ~H"""
    <.panel title={@title}>
      <div id={@id} class="space-y-2 px-4 py-3" role="status">
        <span class="sr-only">Loading {String.downcase(@title)}…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
        <span class="ix-skel"></span>
      </div>
    </.panel>
    """
  end

  defp tile_skeleton(assigns) do
    ~H"""
    <span class="ix-skel is-figure" role="status"><span class="sr-only">Loading</span></span>
    """
  end

  defp narrowed_by?(filter, fields),
    do: Enum.any?(Filter.clauses(filter), fn {field, _op, _value} -> field in fields end)

  attr :href, :string, default: nil
  attr :class, :string, default: nil

  attr :unlinked_title, :string,
    default: "This destination cannot retain the active filters",
    doc: "why there is no link, when `href` is nil"

  attr :rest, :global
  slot :inner_block, required: true

  defp scoped_link(assigns) do
    ~H"""
    <.link :if={@href} navigate={@href} class={@class} {@rest}>{render_slot(@inner_block)}</.link>
    <span
      :if={!@href}
      class={[@class, "cursor-default no-underline text-muted"]}
      {Map.put(@rest, :title, @unlinked_title)}
    >{render_slot(@inner_block)}</span>
    """
  end

  # `/turns` admits an org-wide reader only (`AccessPolicy.allowed?/2`). For
  # anyone else a set of turns is a plain figure: no link, and no claim that
  # the filters are why.
  defp turns_href(_leaves, _filter, false), do: nil
  defp turns_href(leaves, filter, true), do: scope_href(:turns, leaves, filter)

  defp unlinked_title(true), do: "This destination cannot retain the active filters"
  defp unlinked_title(false), do: nil

  defp ctx(filter), do: %{window: filter.time_range, via: :insights}

  # Outputs, carrying the window and the person-shaped scope. What an output
  # is not (a label, an archetype) has no meaning there and stays behind.
  defp outputs_href(filter) do
    if narrowed_by?(filter, [:backend, :request_class, :user]),
      do: nil,
      else: supported_outputs_href(filter)
  end

  defp supported_outputs_href(filter) do
    carried =
      filter
      |> Filter.clauses()
      |> Enum.filter(fn {field, _op, _value} -> field in [:key, :org_unit, :principal] end)
      |> Enum.reduce(Filter.new(:outputs), &Filter.put(&2, &1))

    Drill.to({:outputs, carried}, ctx(filter))
  end

  # Spend, for the same requests. Only when every clause carries: a label,
  # archetype or outcome narrows requests here through the sessions that
  # served them, which Spend cannot, so its total would be a different
  # population's. Nothing to break down when nothing is priced.
  defp spend_href(%{cost_usd: nil}, _filter), do: nil

  defp spend_href(_spend, filter) do
    carried = Filters.carry(filter, IxwayWeb.SpendLive.filter_spec(), @filter_opts)

    if length(Filter.clauses(carried)) == length(Filter.clauses(filter)),
      do: Drill.to({:spend, carried}, ctx(filter))
  end

  # Recurring work's Repeats method reads the same vocabulary as this page, so the whole scope
  # goes with the reader.
  defp repetition_href(filter) do
    if narrowed_by?(filter, [:backend, :request_class, :user]),
      do: nil,
      else:
        Filters.link(~p"/inference-debt?method=repeats", filter,
          default_window: :month,
          via: :insights
        )
  end

  # "Open in Data Explorer" for the two panels a spec can reproduce: sessions by
  # archetype, and labeled turns by activity and domain. Each is the page's
  # filter moved onto the spec's entity, and a clause that cannot move makes
  # the link say so rather than open a different population. "Where the money
  # went" has no link: its residual rows (requests that served no labeled
  # turn) are a partition Explore has no measure for.
  defp archetypes_link(filter) do
    {sessions, dropped} = ExploreLink.retarget(filter, :sessions)

    %{
      spec:
        ExploreLink.spec(
          sessions,
          ["archetype"],
          [%{"count" => true}, %{"sum" => "request_count"}],
          %{
            "order_by" => [%{"count" => "desc"}]
          }
        ),
      dropped: dropped
    }
  end

  defp mix_link(filter) do
    {turns, dropped} = ExploreLink.retarget(filter, :turns)
    turns = Filter.put(turns, {:labeled, :eq, true})

    %{
      spec:
        ExploreLink.spec(turns, ["activity", "domain"], [%{"count" => true}], %{
          "order_by" => [%{"count" => "desc"}]
        }),
      dropped: dropped
    }
  end

  # A dashboard narrowed to a row (ADR-0064): the aggregate tables here
  # resolve to sets of turns or sessions, and `/turns` and `/sessions` are
  # where those sets are listed — under this page's scope, the row's own
  # leaves replacing the page's clause on the same field. `/turns` has no
  # session-label field, so archetype and outcome stay behind rather than
  # land as ignored chips.
  defp scope_href(:turns, leaves, filter) do
    if narrowed_by?(filter, [:request_class, :user]),
      do: nil,
      else: supported_scope_href(:turns, leaves, filter)
  end

  defp scope_href(view, leaves, filter), do: supported_scope_href(view, leaves, filter)

  defp supported_scope_href(view, leaves, filter) do
    base =
      case view do
        :turns -> %{filter | entity: :turns} |> Filter.drop(:archetype) |> Filter.drop(:outcome)
        _sessions -> filter
      end

    narrowed =
      Enum.reduce(leaves, base, fn {field, _op, _value} = leaf, acc ->
        acc |> Filter.drop(field) |> Filter.put(leaf)
      end)

    Drill.to({view, narrowed}, ctx(filter))
  end

  # Sessions of one archetype; the unsummarized row names no archetype.
  defp archetype_href(row, filter, outcome \\ nil)

  defp archetype_href(%{archetype: archetype}, filter, outcome) do
    if archetype == Insights.unsummarized_label() do
      nil
    else
      scope_href(
        :sessions,
        [{:archetype, :eq, archetype}] ++ if(outcome, do: [{:outcome, :eq, outcome}], else: []),
        filter
      )
    end
  end

  defp mix_href(%{activity: activity, domain: domain}, filter, turns_open?),
    do: turns_href([{:activity, :eq, activity}, {:domain, :eq, domain}], filter, turns_open?)

  # The two residual buckets are styled apart from the purposes: they are
  # spend, but they are not work anyone asked for, and a reader scanning the
  # bars should not mistake them for an activity.
  # Resolved at call time, not compile time: a module attribute here would
  # make every edit to `Insights` recompile this view, which is what
  # `mix xref --label compile-connected` fails the build over.
  defp residual?(activity), do: activity in Map.values(Insights.residual_labels())

  # Keyword bars are plain counts, never shares: they overlap (a turn carries
  # up to five), so there is no whole for them to be a part of.
  defp keyword_rows(keywords, filter, turns_open?) do
    Enum.map(keywords, fn row ->
      %{
        label: row.keyword,
        value: row.turns,
        drill: turns_href([{:keyword, :eq, row.keyword}], filter, turns_open?)
      }
    end)
  end

  # Purpose rows: a purpose is a set of turns and drills to them; a residual
  # is a reason, not a slice, so it names no turns.
  defp purpose_rows(purpose_spend, filter, turns_open?) do
    Enum.map(purpose_spend, fn row ->
      %{
        label: Terms.label(:activity, row.activity),
        key: row.activity,
        value: row.cost_usd,
        unpriced: is_nil(row.cost_usd),
        requests: row.requests,
        drill:
          if(!residual?(row.activity),
            do: turns_href([{:activity, :eq, row.activity}], filter, turns_open?)
          )
      }
    end)
  end

  defp turn_rows(turn_bars, filter, turns_open?) do
    Enum.map(turn_bars, fn row ->
      %{
        label: Terms.label(:activity, row.activity),
        key: row.activity,
        value: row.turns,
        drill: turns_href([{:activity, :eq, row.activity}], filter, turns_open?)
      }
    end)
  end

  # Spend by purpose colours the real purposes once; the residual buckets stay
  # in the neutral grey, which is what they are (see `residual?/1`).
  defp activity_colors(purpose_spend) do
    purpose_spend
    |> Enum.reject(&residual?(&1.activity))
    |> Enum.map(&{&1.activity, &1.cost_usd})
    |> Breakdown.colors()
  end

  defp purpose_info do
    "Each request counts toward the purpose of the turn it served. Overhead is harness, " <>
      "compaction and labeler traffic; unplaced has no turn boundary. Every request lands " <>
      "in one row, so the rows sum to the invoice. Turns count labeled turns."
  end

  attr :measure, :atom, required: true

  defp purpose_measure_switch(assigns) do
    ~H"""
    <div class="ix-window" role="group" aria-label="Measure">
      <button
        :for={measure <- ~w(money turns)}
        id={"purpose-measure-#{measure}"}
        type="button"
        phx-click="measure"
        phx-value-measure={measure}
        aria-pressed={to_string(Atom.to_string(@measure) == measure)}
      >
        {String.capitalize(measure)}
      </button>
    </div>
    """
  end

  # Turns by activity, summed over domains, largest first. Each turn carries
  # one activity, so the rows partition the labeled turns.
  defp turns_by_activity(mix) do
    mix
    |> Enum.group_by(& &1.activity, & &1.turns)
    |> Enum.map(fn {activity, turns} -> %{activity: activity, turns: Enum.sum(turns)} end)
    |> Enum.sort_by(& &1.turns, :desc)
  end

  # How much of the spend the purposes place: the residual rows (overhead,
  # unplaced) are spend, but not spend a purpose explains.
  defp money_coverage(purpose_spend, spend) do
    placed =
      purpose_spend
      |> Enum.reject(&residual?(&1.activity))
      |> Enum.flat_map(&List.wrap(&1.cost_usd))
      |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

    base =
      case percent_of(placed, spend.cost_usd) do
        "—" -> nil
        share -> "#{share} of spend placed to a purpose"
      end

    case {base, spend.unpriced} do
      {nil, _} -> "—"
      {base, 0} -> base
      {base, unpriced} -> "#{base} · #{unpriced_text(unpriced)}"
    end
  end

  defp turn_coverage(%{turns: 0}), do: "No turns yet"

  defp turn_coverage(coverage),
    do: "#{delimit(coverage.labeled_turns)} of #{delimit(coverage.turns)} turns labeled"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:insights}
      filter={@filter}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="Purpose"
          scope={
            ScopeLine.read(@filter, {@org_coverage.turns, "turn"}, @read_at,
              filtered: Filters.filtered?(@filter, @filter_opts)
            )
          }
          ask={%{page: "Purpose", window: Filters.window_short(@filter)}}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:info label="About purpose">
            What the spend was for: purpose by money and turns, session shapes and keywords.
          </:info>
        </.page_heading>

        <div class="flex items-center gap-2">
          <span
            :if={@loading?}
            id="insights-loading"
            class="loading loading-dots loading-sm text-base-content/40"
            title="Reading labels and spend"
          ></span>
          <button
            id="insights-refresh"
            aria-label="Refresh insights"
            phx-click="refresh"
            disabled={@loading?}
            class="btn btn-sm btn-ghost"
          >
            <.icon name="hero-arrow-path" class="size-4" />
          </button>
        </div>
      </div>
      <Layouts.page_tabs active={:insights} filter={@filter} />

      <.filter_bar
        primary={[:archetype, :activity, :outcome, :principal, :org_unit]}
        id="insights-filters"
        dims={@dims}
        filter={@filter}
        opts={@filter_opts}
        options={@options}
        counts={@counts}
        presets={Filters.org_presets()}
      />

      <.scope_banner
        filter={@filter}
        opts={@filter_opts}
        via={@via}
        clear={~p"/insights"}
        options={@options}
      />
      <p
        :if={narrowed_by?(@filter, [:backend, :request_class, :user])}
        id="insights-limited-drills"
        class="px-4 py-2 text-sm text-muted"
      >
        Detail links are unavailable where the selected filters cannot be kept.
      </p>

      <%!--
        A read that died is said out loud rather than left to look like an
        empty plane — the same honesty rule the "labeling is off" banner
        follows one element down.
      --%>
      <div :if={@failed} id="insights-failed" class="alert alert-error alert-soft text-sm">
        <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
        <span>
          Reading labels and spend failed. Retry with the refresh button; the server log has
          the reason.
        </span>
      </div>

      <%!--
        Off is the only labeling state this page leads with: every panel
        below reads labels, and "not labeled yet" is already the coverage
        line's job. The words and the step are `IxwayWeb.Labeling`'s, so the
        session page and /turns say the same thing.
      --%>
      <Labeling.notice
        :if={@labeling == :off}
        reader={IxwayWeb.AccessPolicy.link_admission(@current_scope)}
        id="insights-extraction-off"
        topic={:turns_pending}
        state={:off}
      >
        Labeling sends prompt text to a model you choose, so it starts off. The repeated-tasks
        report on Recurring work needs no labels.
      </Labeling.notice>

      <div class="ix-stats">
        <.stat
          id="insights-spend"
          label={Terms.measure(:spend)}
          icon="hero-banknotes"
          tone={:hero}
          hint={Filters.window_short(@filter)}
          href={if(@spend_open? and landed?(@landed, :money), do: spend_href(@spend, @filter))}
        >
          <.tile_skeleton :if={!landed?(@landed, :money)} />
          <.money :if={landed?(@landed, :money)} compact amount={@spend.cost_usd} />
        </.stat>
        <.stat
          id="insights-products"
          label={Terms.produced(:output)}
          icon="hero-cube"
          hint="Detector-proven"
          href={outputs_href(@filter)}
        >
          <.tile_skeleton :if={!landed?(@landed, :ledger)} />
          <.metric_number :if={landed?(@landed, :ledger)} value={@product_total} />
        </.stat>
        <.stat
          id="insights-labeled"
          label="Labeled turns"
          icon="hero-tag"
          hint="One label per turn"
          href={turns_href([], @filter, @turns_open?)}
        >
          <.tile_skeleton :if={!landed?(@landed, :mix)} />
          <.metric_number
            :if={landed?(@landed, :mix)}
            value={@mix |> Enum.map(& &1.turns) |> Enum.sum()}
          />
        </.stat>
      </div>

      <%!--
        Everything below waits on a landed read. Not on `@loading?`: a refresh
        keeps the last answer on screen while it re-reads, and only a page
        that has never read anything shows nothing.
      --%>
      <%!--
        The denominators. `sessions` counts conversations, not session rows —
        a plane labeling through the `self` backend opens one session per
        labeling call, and the raw row count can be a multiple of the real figure.
      --%>
      <p :if={landed?(@landed, :coverage)} id="insights-coverage" class="text-sm text-base-content/60">
        <span class="font-medium text-base-content">
          {delimit(@org_coverage.sessions)} sessions
        </span>
        <span id="insights-session-coverage">
          · {delimit(@org_coverage.summarized_sessions)} of {delimit(@org_coverage.sessions)} sessions summarized<span :if={
            @org_coverage.summarized_sessions < @org_coverage.sessions
          }>, {delimit(@org_coverage.sessions - @org_coverage.summarized_sessions)} pending</span>
        </span>
        <span :if={@org_coverage.models != []} class="text-xs">
          · measured by {Enum.join(@org_coverage.models, ", ")} · taxonomy {Enum.join(
            @org_coverage.taxonomies,
            ", "
          )}
        </span>
        <%!--
          The scope is stated where the denominators are: a narrowed page
          counts the sessions, turns and requests the filter admits, and a
          product with no turn to be admitted through is not among them.
        --%>
        <span :if={!Insights.unscoped?(@filter)} id="insights-scope" class="text-xs">
          · narrowed to the filter
        </span>
      </p>

      <.panel_skeleton
        :if={!(landed?(@landed, :money) and landed?(@landed, :mix))}
        id="money-loading"
        title="Purpose"
      />
      <Breakdown.breakdown
        :if={landed?(@landed, :money) and landed?(@landed, :mix) and @measure == :money}
        id="purpose-spend"
        panel_id="purpose-panel"
        title="Spend by purpose"
        subtitle={Filters.window_short(@filter)}
        rows={purpose_rows(@purpose_spend, @filter, @turns_open?)}
        unit={:usd}
        total={@spend.cost_usd}
        caption="spend"
        colors={@activity_colors}
        heading="Activity"
        measure={Terms.measure(:spend)}
        columns={[%{label: "Requests", field: :requests, unit: :count}]}
        empty_reason={:none_yet}
        empty_title="No spend recorded yet"
      >
        <:info label="About the purpose report">
          {purpose_info()}
        </:info>
        <:actions>
          <.purpose_measure_switch measure={@measure} />
          <.explore_link
            id="insights-mix-explore"
            filter={@filter}
            spec={@explore.mix.spec}
            dropped={@explore.mix.dropped}
          />
        </:actions>
        <:controls>
          <p id="purpose-coverage" class="px-4 pt-3 font-mono text-xs text-base-content/60">
            {money_coverage(@purpose_spend, @spend)}
          </p>
        </:controls>
        <:table>
          <%!-- drill: none — the same rows as the chart, which drills to their turns --%>
          <.live_component
            module={IxwayWeb.DataTable}
            id="purpose-spend-table"
            rows={@purpose_spend}
            row_id={& &1.activity}
          >
            <:col :let={row} label="Activity" sort={:activity}>
              <.term axis={:activity} value={row.activity} />
            </:col>
            <:col :let={row} label="Spend" sort={:cost_usd} align="right">
              <.money amount={row.cost_usd} unpriced={is_nil(row.cost_usd)} />
            </:col>
            <:col :let={row} label="Requests" sort={:requests} align="right" class="tabular-nums">
              {delimit(row.requests)}
            </:col>
          </.live_component>
        </:table>
      </Breakdown.breakdown>
      <Breakdown.breakdown
        :if={landed?(@landed, :money) and landed?(@landed, :mix) and @measure == :turns}
        id="purpose-turns"
        panel_id="purpose-panel"
        title="Turns by purpose"
        subtitle={Filters.window_short(@filter)}
        rows={turn_rows(@turn_bars, @filter, @turns_open?)}
        unit={:count}
        total={Enum.sum(Enum.map(@turn_bars, & &1.turns))}
        caption="turns"
        colors={@activity_colors}
        heading="Activity"
        measure="Turns"
        empty_reason={:none_yet}
        empty_title="Nothing labeled yet"
      >
        <:info label="About the purpose report">
          {purpose_info()}
        </:info>
        <:actions>
          <.purpose_measure_switch measure={@measure} />
          <.explore_link
            id="insights-mix-explore"
            filter={@filter}
            spec={@explore.mix.spec}
            dropped={@explore.mix.dropped}
          />
        </:actions>
        <:controls>
          <p id="purpose-coverage" class="px-4 pt-3 font-mono text-xs text-base-content/60">
            {turn_coverage(@org_coverage)}
          </p>
        </:controls>
        <:empty>
          <div id="category-mix-empty" class="px-4 py-6 text-sm text-base-content/60">
            Nothing labeled yet.
          </div>
        </:empty>
        <:table>
          <%!--
            The count is a set of turns; `/turns` lists it (ADR-0064). A
            destination that cannot keep the filters stays plain and says so.
          --%>
          <.live_component
            :if={@mix != []}
            module={IxwayWeb.DataTable}
            id="category-mix"
            rows={@mix}
            page_key={{@filter, @mix}}
            row_id={&"#{&1.activity}-#{&1.domain}"}
            row_drill={&mix_href(&1, @filter, @turns_open?)}
          >
            <:col :let={row} label="Activity" sort={:activity} class="font-medium">
              <span
                :if={is_nil(mix_href(row, @filter, @turns_open?))}
                class="cursor-default text-muted"
                title={unlinked_title(@turns_open?)}
              >
                <.term axis={:activity} value={row.activity} />
              </span>
              <.term
                :if={mix_href(row, @filter, @turns_open?)}
                axis={:activity}
                value={row.activity}
              />
            </:col>
            <:col :let={row} label="Domain" sort={:domain}>
              <.term axis={:domain} value={row.domain} />
            </:col>
            <:col :let={row} label="Turns" sort={:turns} align="right" class="tabular-nums">
              {delimit(row.turns)}
            </:col>
          </.live_component>
        </:table>
      </Breakdown.breakdown>

      <%!--
        Sessions compared to sessions, which is the thing a turn rollup can
        never do. `build_out` at N sessions and 8 detector-proven products
        each, beside `research_dig` at 0.2 each, is a sentence no count of
        turns forms — and it is immediately actionable without the page
        editorializing.
      --%>
      <.panel_skeleton
        :if={!landed?(@landed, :archetypes)}
        id="archetypes-loading"
        title="Session archetypes"
      />
      <.panel
        :if={landed?(@landed, :archetypes)}
        title="Session archetypes"
        subtitle="Shape, cost and output"
      >
        <:info label="About session archetypes">
          Every session is in exactly one row, so these sum to the plane. Unsummarized is a
          settled session no labeling pass has reached: counted, never dropped. Outcomes are
          counts; there is deliberately no success rate. Outputs are detector-proven, never
          the labeler's count.
        </:info>
        <:actions>
          <.explore_link
            id="insights-archetypes-explore"
            filter={@filter}
            spec={@explore.archetypes.spec}
            dropped={@explore.archetypes.dropped}
          />
        </:actions>
        <div
          :if={@archetypes == []}
          id="archetypes-empty"
          class="px-4 py-3 text-sm text-base-content/60"
        >
          No sessions in scope yet.
        </div>

        <%!--
          The archetype names the sessions it counts, so the name is the
          anchor to them (ADR-0064); the unsummarized row names nothing and
          stays plain. An outcome pill narrows further.
        --%>
        <.live_component
          :if={@archetypes != []}
          module={IxwayWeb.DataTable}
          id="archetypes"
          rows={@archetypes}
          page_key={{@filter, @archetypes}}
          row_id={& &1.archetype}
          row_drill={&archetype_href(&1, @filter)}
        >
          <:col :let={row} label="Archetype" sort={:archetype} class="font-medium">
            <span class={
              row.archetype == Insights.unsummarized_label() && "italic text-base-content/60"
            }>
              <span
                :if={row.archetype != Insights.unsummarized_label()}
                title="Inferred by a model"
              >
                ✦
              </span>
              <.term axis={:archetype} value={row.archetype} />
            </span>
          </:col>
          <:col :let={row} label="Sessions" sort={:sessions} align="right" class="tabular-nums">
            {delimit(row.sessions)}
          </:col>
          <:col :let={row} label="Spend" sort={:cost_usd} align="right">
            <.money amount={row.cost_usd} unpriced={is_nil(row.cost_usd)} />
          </:col>
          <:col
            :let={row}
            label="Median turns"
            sort={:median_turns}
            align="right"
            class="tabular-nums"
          >
            {delimit(row.median_turns)}
          </:col>
          <%!--
            Detector-proven, never the labeler's count: this is the same
            evidence the `delivered` gate checks against.
          --%>
          <:col
            :let={row}
            label={Terms.produced(:output)}
            sort={:hard_products}
            align="right"
            class="tabular-nums"
          >
            {delimit(row.hard_products)}
          </:col>
          <%!--
            Counts, never a rate. A success percentage would launder
            unsummarized sessions and an LLM judgment into one number with an
            authority none of its inputs have (ADR-0034).
          --%>
          <:col :let={row} label="Outcomes">
            <span class="flex flex-wrap gap-1">
              <.link
                :for={{outcome, n} <- Enum.sort_by(row.outcomes, fn {_o, n} -> -n end)}
                id={"archetype-#{row.archetype}-#{outcome}"}
                navigate={archetype_href(row, @filter, outcome)}
                title={"Sessions of this archetype that ended #{outcome}"}
                class={[
                  "badge badge-xs",
                  outcome == "delivered" && "badge-success badge-soft",
                  outcome in ~w(blocked inconclusive) && "badge-warning badge-soft",
                  outcome in ~w(partial answered) && "badge-ghost"
                ]}
              >
                <.term value={outcome} /> {n}
              </.link>
              <span :if={row.outcomes == %{}} class="text-xs text-base-content/30">—</span>
            </span>
          </:col>
        </.live_component>
      </.panel>

      <div class="grid gap-6 xl:grid-cols-2">
        <.panel_skeleton :if={!landed?(@landed, :mix)} id="mix-loading" title="Keywords" />
        <.panel
          :if={landed?(@landed, :mix)}
          title="Keywords"
          subtitle={"Top #{length(@keywords)} by labeled turns"}
        >
          <:info label="About keywords">
            Ranked by how many labeled turns carry each keyword. A turn carries up to five, so
            keywords overlap and do not sum to the turn count; bars are relative to the largest.
          </:info>
          <div
            :if={@keywords == []}
            id="keywords-empty"
            class="px-4 py-6 text-sm text-base-content/60"
          >
            Nothing labeled yet.
          </div>
          <div :if={@keywords != []} class="px-4 py-3">
            <Charts.bar
              id="keyword-mix"
              rows={keyword_rows(@keywords, @filter, @turns_open?)}
              unit={:count}
              label="Labeled turns by keyword"
              ordered
            />
          </div>
        </.panel>

        <%!--
          What used to be listed here lives where it is worked on, and the
          page says so with a number and a way there (O2).
        --%>
        <.panel id="insights-elsewhere" title="Elsewhere" subtitle="Moved, with a drill">
          <ul class="divide-y divide-base-300 text-sm">
            <li
              id="insights-moved-repetition"
              class="flex items-center justify-between gap-3 px-4 py-3"
            >
              <span>Repeated tasks and commonality clusters</span>
              <.scoped_link
                id="insights-moved-repetition-link"
                href={repetition_href(@filter)}
                class="link link-primary whitespace-nowrap"
              >
                Recurring work
              </.scoped_link>
            </li>
          </ul>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
