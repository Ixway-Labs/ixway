defmodule IxwayWeb.FindingsOverview do
  @moduledoc """
  The findings themselves, for Personal › Findings and Organization ›
  Efficiency: how many of each type and the requests carrying them per day,
  then every finding with its type, tool and that type's own evidence, each
  opening its own page. Re-sent tool results add their token, byte and cache
  figures in a section of their own; other types have no such figures.

  Renders `Ixway.Efficiency.overview/2`'s map and nothing else, so both pages
  show what the recommendations list already admits. Money is left out: no
  cost is known for a finding today, and an unknown never reads as `$0`.
  A tool is read from metadata, so it shows without the reader's content.

  A finding about the reader's own traffic can still sit in a session someone
  else also worked in, whose page refuses them. The hosting page passes the
  `reader` and the sessions it may open (`admitted/2`). Such a session leads
  where `refused_session` says (Personal: the reader's own requests in it), or
  reads as its id without a link, as on the finding's own page.
  """
  use IxwayWeb, :html

  alias Ixway.Query.Filter
  alias IxwayWeb.{Charts, DataTable, Drill, Terms, TimeText}

  # Findings are kept for thirty days (`Ixway.Efficiency.Issues` reads no
  # finding last seen before then), so no window can show more.
  @retained_days 30

  @doc "How many days of findings are retained: the longest window a findings page can answer."
  @spec retained_days() :: pos_integer()
  def retained_days, do: @retained_days

  @doc """
  The presets of `presets` the retained days can answer, so a picker never
  offers a window that would silently return less than it names.
  """
  @spec presets(presets :: [Filter.window()], now :: DateTime.t()) :: [Filter.window()]
  def presets(presets, now \\ DateTime.utc_now()),
    do: Enum.filter(presets, &retained?(%{Filter.new(:requests) | time_range: range(&1)}, now))

  @doc """
  `filter`, or `default` when `filter` names a window that starts before the
  retained days or has no start (`all`, 90d, 1y). A range the reader typed
  is kept as typed: its bounds say what it covers.
  """
  @spec retained(filter :: Filter.t(), default :: Filter.t(), now :: DateTime.t()) :: Filter.t()
  def retained(filter, default, now \\ DateTime.utc_now())

  def retained(%Filter{time_range: %{window: window}} = filter, %Filter{} = default, now)
      when not is_nil(window),
      do: if(retained?(filter, now), do: filter, else: default)

  def retained(%Filter{} = filter, %Filter{}, _now), do: filter

  defp retained?(filter, now) do
    case Filter.time_bounds(filter, now) do
      {nil, _to} -> false
      {from, _to} -> DateTime.compare(from, DateTime.add(now, -@retained_days, :day)) != :lt
    end
  end

  defp range(window), do: %{window: window, from: nil, to: nil}

  @doc """
  The sessions of `overview`'s findings whose page opens for `caller`
  (`IxwayWeb.AccessPolicy.admitted_details/2`), passed back as `admitted`.
  """
  @spec admitted(caller :: struct() | nil, overview :: map() | nil) :: :all | MapSet.t()
  def admitted(caller, overview) do
    refs = for %{session_id: id} when is_binary(id) <- examples(overview), do: {:session, id}
    IxwayWeb.AccessPolicy.admitted_details(caller, refs)
  end

  defp examples(%{examples: examples}), do: examples
  defp examples(_no_overview), do: []

  attr :overview, :map, required: true, doc: "`Ixway.Efficiency.overview/2`"
  attr :via, :atom, required: true, doc: "the hosting page's nav id; every drill names it"
  attr :scope, :string, required: true, doc: "the panels' subtitle prefix, e.g. \"Mine\""
  attr :owners, :boolean, default: false, doc: "show whose finding each one is"
  attr :reader, :map, required: true, doc: "`IxwayWeb.AccessPolicy.link_admission/1`"
  attr :admitted, :any, required: true, doc: "`admitted/2` of this overview"

  attr :refused_session, :any,
    default: nil,
    doc: "session id -> href, for a session whose page refuses the reader; nil leaves it unlinked"

  attr :type_href, :any,
    default: nil,
    doc:
      "type id -> the hosting page narrowed to that type; the By type bars and rows drill to it"

  attr :list, :boolean,
    default: true,
    doc: "false when the hosting page lists the findings itself, so they are not listed twice"

  @doc "The figures row, the two splits, re-sent result facts and the list of findings."
  @spec overview(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def overview(assigns) do
    ~H"""
    <div id="findings-overview" class="space-y-6">
      <.figures totals={@overview.totals} />
      <div class="grid gap-6 lg:grid-cols-2">
        <.by_type rows={@overview.by_type} scope={@scope} type_href={@type_href} />
        <.by_day rows={@overview.by_day} scope={@scope} />
      </div>
      <.replay :if={@overview.replay} replay={@overview.replay} scope={@scope} />
      <.findings_list
        :if={@list}
        rows={@overview.examples}
        ctx={%{via: @via, reader: @reader, admitted: @admitted}}
        refused_session={@refused_session}
        scope={@scope}
        owners={@owners}
      />
    </div>
    """
  end

  attr :totals, :map, required: true

  defp figures(assigns) do
    ~H"""
    <div id="findings-figures" class="grid gap-3 sm:grid-cols-3">
      <%!-- drill: none — these are the figures of the findings listed below --%>
      <.stat id="findings-stat-findings" label="Findings" tone={:hero}>
        <.metric_number value={@totals.findings} />
        <:info label="About findings">
          A pattern worth reviewing, not a measured saving. Request figures cover the 20 most recent
          findings per type and can be lower bounds. Findings of one type are grouped under one
          recommendation for the same work.
        </:info>
      </.stat>
      <.stat id="findings-stat-requests" label="Requests">
        <.metric_number value={@totals.requests} />
        <:info label="About requests">
          Requests that carried a finding. Within a type each is counted once; a request with
          findings of two types counts for each.
        </:info>
      </.stat>
      <.stat id="findings-stat-sessions" label="Sessions">
        <.metric_number value={@totals.sessions} />
        <:info label="About sessions">
          Sessions where a listed finding was most recently seen.
        </:info>
      </.stat>
    </div>
    """
  end

  attr :rows, :list, required: true
  attr :scope, :string, required: true
  attr :type_href, :any, default: nil

  defp by_type(assigns) do
    ~H"""
    <.panel
      viz="findings-by-type-viz"
      id="findings-by-type"
      title="By type"
      subtitle={"#{@scope} · findings"}
    >
      <:info label="About by type">
        Findings of each type, counted in full. Requests sum only the findings listed below, so
        they can be lower bounds. Select a type to list just those.
      </:info>
      <.viz panel_toggle id="findings-by-type-viz" title="Findings, by type">
        <:chart>
          <Charts.bar
            id="findings-by-type-plot"
            unit={:count}
            label="Findings, by type"
            rows={
              for r <- @rows,
                  do: %{label: r.label, value: r.findings, drill: type_drill(@type_href, r.type_id)}
            }
          />
        </:chart>
        <:table>
          <.live_component
            module={DataTable}
            id="findings-by-type-rows"
            rows={@rows}
            row_id={& &1.type_id}
            row_drill={&type_drill(@type_href, &1.type_id)}
            sort={{:findings, :desc}}
          >
            <:col :let={row} label="Type" sort={:label}>{row.label}</:col>
            <:col :let={row} label="Findings" sort={:findings} align="right">
              {delimit(row.findings)}
            </:col>
            <:col :let={row} label="Requests (listed)" sort={:requests} align="right">
              {delimit(row.requests)}
            </:col>
          </.live_component>
        </:table>
      </.viz>
    </.panel>
    """
  end

  defp type_drill(nil, _type_id), do: nil
  defp type_drill(href, type_id), do: href.(type_id)

  attr :rows, :list, required: true
  attr :scope, :string, required: true

  defp by_day(assigns) do
    assigns = assign(assigns, :days, axis(assigns.rows))

    ~H"""
    <.panel
      viz="findings-by-day-viz"
      id="findings-by-day"
      title="Requests with findings per day"
      subtitle={"#{@scope} · by type"}
    >
      <:info label="About requests with findings per day">
        Each day, the requests that carried a finding of each type. Days are UTC.
      </:info>
      <.viz panel_toggle id="findings-by-day-viz" label="Requests with findings per day">
        <:chart>
          <Charts.stacked
            :if={@rows != []}
            id="findings-by-day-plot"
            unit={:count}
            label="Requests with findings per day, by type"
            x={Enum.map(@days, &day_key/1)}
            series={series(@rows)}
          />
          <p :if={@rows == []} class="px-4 py-6 text-sm text-base-content/60">—</p>
        </:chart>
        <:table>
          <.live_component
            module={DataTable}
            id="findings-by-day-rows"
            rows={@rows}
            row_id={&"#{&1.day}-#{&1.type_id}"}
            sort={{:day, :desc}}
          >
            <:col :let={row} label="Day" sort={:day}>
              {Date.to_iso8601(row.day)}
            </:col>
            <:col :let={row} label="Type" sort={:label}>{row.label}</:col>
            <:col :let={row} label="Requests" sort={:requests} align="right">
              {delimit(row.requests)}
            </:col>
          </.live_component>
        </:table>
      </.viz>
    </.panel>
    """
  end

  attr :replay, :map, required: true
  attr :scope, :string, required: true

  defp replay(assigns) do
    ~H"""
    <.panel
      id="findings-replay"
      title="Re-sent tool results"
      subtitle={"#{@scope} · #{plural(@replay.findings, "finding")}"}
    >
      <:info label="About re-sent tool results">
        Large tool results carried forward in later requests. Only this type re-sends content
        already sent. Tokens are counted locally, not billed.
      </:info>
      <%!-- drill: none — these are the facts of the re-sent results listed below --%>
      <.fact_list id="findings-replay-figures" class="p-4">
        <:item label="Requests">
          <span id="findings-stat-replay-requests">{delimit(@replay.requests)}</span>
        </:item>
        <:item label="Tokens re-sent" hint="counted locally, not billed">
          <span id="findings-stat-tokens"><.token_count count={@replay.tokens} /></span>
        </:item>
        <:item label="Bytes re-sent">
          <span id="findings-stat-bytes">{size(@replay.bytes)}</span>
        </:item>
        <:item label="Cache hits" hint="of requests with a recorded outcome">
          <span id="findings-stat-cache">{percent(@replay.cache_hit_share)}</span>
        </:item>
      </.fact_list>
    </.panel>
    """
  end

  attr :rows, :list, required: true
  attr :ctx, :map, required: true, doc: "the drill context: via, reader and admitted sessions"
  attr :refused_session, :any, default: nil
  attr :scope, :string, required: true
  attr :owners, :boolean, default: false

  defp findings_list(assigns) do
    ~H"""
    <.panel
      id="findings-list"
      title="Each finding"
      subtitle={"#{@scope} · #{delimit(length(@rows))} in selection"}
    >
      <:info label="About the findings list">
        Each row is one finding. Open one to see its evidence and review it.
      </:info>
      <div :if={@rows == []} class="px-4 py-6 text-sm text-base-content/60">
        No findings in this selection.
      </div>
      <.live_component
        :if={@rows != []}
        module={DataTable}
        id="findings-rows"
        paginate={true}
        rows={@rows}
        row_id={& &1.id}
        row_drill={&Drill.to({:finding, &1.id}, @ctx)}
        sort={{:last_seen_at, :desc}}
      >
        <:col :let={row} label="Type" sort={:type_label}>
          <span class="font-medium">{row.type_label}</span>
        </:col>
        <:col :let={row} label="Tool" sort={&(tool(&1) || "")} field={:tool}>
          <span :if={tool(row)}>{tool(row)}</span>
          <span :if={is_nil(tool(row))} class="text-base-content/60">unknown tool</span>
        </:col>
        <:col :let={row} :if={@owners} label="Owner" sort={&owner(&1)} field={:owner}>
          {owner(row)}
        </:col>
        <:col :let={row} label="Observed" field={:metrics}>
          {evidence(row)}
        </:col>
        <:col :let={row} label="Requests" sort={:requests} align="right">
          {delimit(row.requests)}
        </:col>
        <:col :let={row} label="Session" sort={:session_id}>
          <.short_id
            value={row.session_id}
            href={session_href(row.session_id, @ctx, @refused_session)}
          />
        </:col>
        <:col :let={row} label="Review" sort={:review_state}>
          <.review_badge state={row.review_state} />
        </:col>
        <:col :let={row} label={Terms.measure(:last_activity)} sort={:last_seen_at}>
          {TimeText.display(row.last_seen_at, :short)}
        </:col>
      </.live_component>
    </.panel>
    """
  end

  @replay "ixway.tool_result_replay"
  @definition "ixway.tool_definition_exposure"
  @retry "ixway.retry_streak"

  defp session_href(nil, _ctx, _refused), do: nil

  defp session_href(id, ctx, refused),
    do: Drill.to({:session, id}, ctx) || (refused && refused.(id))

  defp owner(%{owner: %{name: name}}), do: name
  defp owner(_row), do: "—"

  defp tool(%{tool: tool}) when is_binary(tool), do: tool

  defp tool(%{metrics: %{"tool_names" => [_ | _] = names}}), do: Enum.join(names, ", ")
  defp tool(_), do: nil

  # One line of each type's own measurements; a figure that was not measured
  # is left out rather than shown as zero.
  defp evidence(%{type_id: @replay} = row) do
    join([
      row.result_bytes && "#{size(row.result_bytes)} result",
      row.resent && "re-sent #{delimit(row.resent)}×",
      row.tokens && "#{delimit(row.tokens)} tokens",
      row.cache_total > 0 &&
        "#{delimit(row.cache_hits)} of #{delimit(row.cache_total)} cache hits"
    ])
  end

  defp evidence(%{type_id: @definition, metrics: m}) do
    join([
      m["definition_bytes"] && "#{size(m["definition_bytes"])} definition",
      m["distinct_requests"] && "supplied in #{delimit(m["distinct_requests"])} requests",
      invocations(m["same_name_invocations"])
    ])
  end

  defp evidence(%{type_id: @retry, metrics: m}) do
    join([
      m["failed_attempts"] && "failed #{delimit(m["failed_attempts"])}× with one input",
      m["distinct_error_results"] && errors(m["distinct_error_results"])
    ])
  end

  defp evidence(_), do: "—"

  defp invocations(nil), do: nil
  defp invocations(0), do: "never invoked"
  defp invocations(n), do: "invoked #{delimit(n)}×"

  defp plural(1, noun), do: "1 #{noun}"
  defp plural(n, noun), do: "#{delimit(n)} #{noun}s"

  defp errors(1), do: "same error each time"
  defp errors(n), do: "#{delimit(n)} different errors"

  defp join(parts) do
    case Enum.filter(parts, &is_binary/1) do
      [] -> "—"
      kept -> Enum.join(kept, " · ")
    end
  end

  @doc """
  A finding's review state, the one badge and the one `Review` header wherever
  it is listed. A category, so a neutral chip; absent reads `—`.
  """
  attr :state, :any, required: true
  attr :id, :string, default: nil

  @spec review_badge(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def review_badge(assigns) do
    ~H"""
    <span id={@id} class="badge badge-ghost badge-sm">{review_word(@state)}</span>
    """
  end

  defp review_word(nil), do: "—"
  defp review_word(state), do: state |> to_string() |> String.replace("_", " ")

  # Every UTC day from the first to the last, so a quiet day is a gap you can
  # see rather than two bars side by side.
  defp axis([]), do: []

  defp axis(rows) do
    {first, last} = rows |> Enum.map(& &1.day) |> Enum.min_max(Date)
    Date.range(first, last) |> Enum.to_list()
  end

  defp day_key(day), do: Date.to_iso8601(day) <> "T00:00:00Z"

  defp series(rows) do
    rows
    |> Enum.group_by(& &1.label)
    |> Enum.sort_by(fn {label, points} -> {-Enum.sum_by(points, & &1.requests), label} end)
    |> Enum.map(fn {label, points} ->
      %{key: label, points: for(p <- points, do: {day_key(p.day), p.requests})}
    end)
  end

  defp size(bytes), do: IxwayWeb.Metric.bytes(bytes)
end
