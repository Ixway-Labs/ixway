defmodule IxwayWeb.CompositionLive do
  @moduledoc """
  The composition of all attributed tokens, merged across sessions.

  The session page answers "where did *this* conversation's tokens go"; this
  page answers what everything was — tool definitions, tool results,
  thinking, system prompt — over a chosen window of traffic. It is the
  cross-session view: the bucket table, the agent split and the tool breakdown are all
  projections of one `Ixway.Observe.Composition.breakdown/1`, so they cannot
  disagree with each other, and the breakdown conserves — every live
  attribution lands in exactly one bucket, `other` included, so the page is
  a complete account rather than a sample.

  ## The drill-down target

  The page's scope is its URL — an `Ixway.Query.Filter` read by
  `IxwayWeb.Filters`: window, key, model, backend, class, derived session,
  composition bucket, skill, and the person or org unit the requests attribute to
  (ADR-0065). That is what makes it the landing spot for the spend and
  overview pages' by-model rows: clicking a model there opens *that model's*
  composition here, with a chip saying so. In the other direction, a tool
  in the breakdown expands into the sessions its tokens sat in — the answer
  to "why is Bash so big" is a list of conversations, each a link.

  `?tool=` is the page's own param, not a filter: it focuses a panel on one
  tool *under* the scope, and the panel's share-of-everything figure needs
  the breakdown left whole. The codec leaves it to the page
  (`page_params`), and the filter links carry it along.

  `?skill=` narrows the attribution rows to the calls listed on that skill's
  Tools panel, including calls inherited by spawned agents.

  `?usage=input|output|cached` opens provider-tier request evidence over the
  same attributed-request scope as the usage chart. Its database-paged rows
  retain every filter, including bucket; a filter or tier change starts at page one.

  ## Queried, not folded

  Attributions are derivation output: they do not exist at settlement and
  cannot be folded from the ingest tail. Same posture as `/waste` — read on
  demand, refresh on request, and say when the read was taken.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.ExploreLink, only: [explore_link: 1]
  import IxwayWeb.FilterComponents

  import IxwayWeb.CompositionLive.ToolDetails

  alias Ixway.Observe.Composition
  alias Ixway.Observe.Extract.Insights
  alias Ixway.Query.{Filter, ReadPolicy}

  alias IxwayWeb.{
    AccessPolicy,
    AsyncRead,
    Breakdown,
    Charts,
    Drill,
    ExploreLink,
    Filters,
    Labeling,
    Pagination,
    ScopeLine,
    SkillsLive,
    Terms,
    TimeText
  }

  # This page's allowlist, and how its URL is read. See `IxwayWeb.Filters`.
  @dims [
          :window,
          :key,
          :model,
          :backend,
          :request_class,
          :session,
          :bucket,
          :skill,
          :project,
          :harness,
          :org_unit,
          :principal
        ] ++ [:work_repository]
  @filter_opts [
    entity: :requests,
    default_window: :week,
    page_params: ["tool", "usage", "usage_page"]
  ]

  @doc """
  The page's allowlist and codec options, for a reader that parses its URL
  the way it does — the tab strip, which carries into this page only what
  it reads (`IxwayWeb.Layouts.page_tabs/1`).
  """
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  @tool_sizes [10, 25, 50, 100, :all]

  # Which columns of the tool breakdown sort. Matched by name, never converted.
  @sort_fields %{"tools" => [:name, :tokens]}
  @text_fields [:name]

  # Exactly measured share of a bucket's tokens; an empty bucket has none.
  defp measured_share(%{tokens: 0}), do: nil
  defp measured_share(row), do: row.exact_tokens / row.tokens

  defp invocation_kind("agent_type"), do: "agent"
  defp invocation_kind(kind), do: kind

  defp scope_line(filter, %{total: total}, read_at) when is_integer(total),
    do: ScopeLine.read(filter, {total, "token"}, read_at)

  defp scope_line(filter, _breakdown, _read_at), do: ScopeLine.read(filter, nil, nil)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Composition")
     |> assign(:reader, AccessPolicy.link_admission(socket.assigns.current_scope))
     |> Filters.assign_reader_dims(@dims, :requests)
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.org_presets())
     # A configuration fact: why a focused tool has no labeled calls.
     |> assign(:labeling, Labeling.state())
     |> assign(:paging, %{"tools" => Pagination.new(10, @tool_sizes)})
     |> assign(:sorts, %{"tools" => {nil, :asc}})
     |> assign(:loading?, true)
     |> assign(:failed, false)
     |> assign(empty_read())}
  end

  # The scope lives in the URL so a drilled-down composition is linkable —
  # the spend and overview pages' by-model rows land here with `?model=`
  # (and `backend` when the row named one), and every tool name on the
  # spend and session panels lands with `?tool=`, which opens the focused
  # detail panel below. `?window=` rides along so a link from a 30-day spend
  # view answers over the same 30 days rather than this page's default week.
  @impl true
  def handle_params(params, _uri, socket) do
    socket = Filters.assign_reader_dims(socket, @dims, :requests)
    tool = blank_to_nil(params["tool"])
    filter = Filters.parse(params, socket.assigns.dims, @filter_opts)
    usage = usage_key(params["usage"])
    usage_page = positive_page(params["usage_page"])

    {:noreply,
     socket
     |> assign(:filter, filter)
     |> assign(:explore, %{buckets: buckets_link(filter), tools: tools_link(filter)})
     |> assign(:via, Filters.via(params))
     |> assign(:usage, usage)
     |> assign(:usage_page, usage_page)
     |> assign(:tool, tool)
     |> assign(:clear, clear_path(tool, usage))
     |> assign(empty_read())
     |> load()}
  end

  defp authorized_handle_event("filter", params, socket) do
    # The whole form posts at once and the codec reads it as a URL would;
    # the focused tool is the page's own and rides along untouched.
    {:noreply,
     push_patch(socket,
       to:
         ~p"/agents/composition?#{with_tool(Filters.to_params(params, socket.assigns.dims, @filter_opts), socket)}"
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: socket.assigns.clear)}

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, load(socket)}

  # A tool row opens into the sessions its tokens sat in. The detail is
  # queried on first open and cached until the scope changes — `load/1`
  # clears the cache, because a detail read under an old scope answering a
  # new one is exactly the disagreement this page exists to rule out.
  defp authorized_handle_event("tool_detail", %{"name" => name}, socket) do
    socket = update(socket, :open_tools, &toggle(&1, name))

    socket =
      if MapSet.member?(socket.assigns.open_tools, name) and
           not Map.has_key?(socket.assigns.tool_details, name) do
        detail =
          name
          |> Composition.tool_detail(scope(socket))
          |> with_admitted(socket.assigns.current_scope)

        update(socket, :tool_details, &Map.put(&1, name, detail))
      else
        socket
      end

    {:noreply, socket}
  end

  defp authorized_handle_event("sort", %{"table" => table, "field" => field}, socket)
       when is_map_key(@sort_fields, table) do
    case Enum.find(@sort_fields[table], &(Atom.to_string(&1) == field)) do
      nil ->
        {:noreply, socket}

      field ->
        natural = if field in @text_fields, do: :asc, else: :desc
        sort = next_sort(socket.assigns.sorts[table], field, natural)

        {:noreply,
         socket
         |> update(:sorts, &Map.put(&1, table, sort))
         |> update(:paging, &Map.put(&1, "tools", Pagination.new(10, @tool_sizes)))}
    end
  end

  defp authorized_handle_event(event, params, socket) when event in ~w(paginate page_size) do
    {:noreply, update(socket, :paging, &Pagination.apply_event(&1, params))}
  end

  # The read is the slow part (seconds at `window=all`), so it runs in a
  # task: the heading, filters and scope render at once and the panels hold
  # skeletons. A newer `start_async(:read, …)` replaces the earlier ref, and
  # LiveView drops a result whose ref is no longer current, so a stale scope
  # cannot overwrite a newer one.
  defp load(socket) do
    scope = scope(socket)
    tool = socket.assigns.tool
    # Per-call summaries are content (`Query.Disclosure`): read afresh, so a
    # withdrawn grant stops the drill-down at the next load, not at remount.
    # They are also prose: hidden when `query.prose_visible` is off, as Explore does.
    content? =
      IxwayWeb.AccessPolicy.org_content?(socket.assigns.current_scope) and
        ReadPolicy.current()["query.prose_visible"] == true

    usage = socket.assigns.usage
    usage_page = socket.assigns.usage_page
    caller = socket.assigns.current_scope

    socket
    |> assign(:loading?, true)
    |> assign(:failed, false)
    |> start_async(:read, fn -> read_plane(scope, tool, usage, usage_page, content?, caller) end)
  end

  @impl true
  def handle_async(:read, {:ok, read}, socket) do
    {:noreply,
     socket
     |> assign(:loading?, false)
     |> assign(read)
     |> assign(:open_tools, MapSet.new())
     |> assign(:tool_details, %{})}
  end

  def handle_async(:read, {:exit, _reason}, socket) do
    {:noreply, socket |> assign(:loading?, false) |> assign(:failed, true)}
  end

  defp empty_read do
    %{
      breakdown: nil,
      usage_parts: [],
      usage_detail: nil,
      composition_spend: nil,
      tools: [],
      by_agent: [],
      by_invocation: [],
      bucket_colors: %{},
      tool_focus: nil,
      read_at: nil,
      open_tools: MapSet.new(),
      tool_details: %{}
    }
  end

  # The plane's reads are independent, so they run a few at a time rather than
  # one after another; only the focused tool needs the breakdown first.
  defp read_plane(scope, tool, usage, usage_page, content?, caller) do
    reads = [
      usage_parts: fn -> Composition.usage_breakdown(scope) end,
      composition_spend: fn -> Composition.spend(scope) end,
      breakdown: fn -> Composition.breakdown(scope) end,
      by_invocation: fn -> Composition.by_invocation(scope) end,
      by_agent: fn -> Composition.by_agent(scope) end,
      usage_detail: fn -> if(usage, do: Composition.usage_detail(usage, scope, usage_page)) end
    ]

    plane =
      reads
      |> Task.async_stream(fn {key, read} -> {key, read.()} end,
        max_concurrency: 4,
        timeout: :infinity
      )
      |> Map.new(fn {:ok, entry} -> entry end)

    tools = tools(plane.breakdown)

    Map.merge(plane, %{
      tools: tools,
      bucket_colors: Breakdown.colors(Enum.map(plane.breakdown.buckets, &{&1.key, &1.tokens})),
      tool_focus: focus_tool(tool, tools, scope, content?, caller),
      read_at: DateTime.utc_now()
    })
  end

  # The `?tool=` panel: its own read, not a row in the paginated table — the
  # tool a link lands on may be ranked past page one, and a landing that
  # depends on pagination is a landing that sometimes shows nothing.
  defp focus_tool(nil, _tools, _scope, _content?, _caller), do: nil

  defp focus_tool(name, tools, scope, content?, caller) do
    intents = if(content?, do: Insights.tool_call_intents(name, scope), else: [])

    %{
      name: name,
      summary: Enum.find(tools, &(&1.name == name)),
      detail: name |> Composition.tool_detail(scope) |> with_admitted(caller),
      # The sampled tier's intent labels land where this drill-down reader is
      # looking, and the activity split conserves against the same scoped total
      # the panel states.
      # LLM-written per-call summaries are content: only a reader holding
      # `content_read` on every project gets them, as Explore treats `summary`.
      intents: intents,
      intents_admitted: AccessPolicy.admitted_details(caller, session_refs(intents)),
      intents_hidden?: not content?,
      activity_split: Insights.tool_activity_split(name, scope)
    }
  end

  # The sessions a detail lists, narrowed to those whose page admits the
  # reader (`AccessPolicy.admitted_details/2`): an aggregate reader who is not
  # org-wide opens only sessions wholly their own.
  defp with_admitted(detail, caller),
    do:
      Map.put(
        detail,
        :admitted,
        AccessPolicy.admitted_details(caller, session_refs(detail.sessions))
      )

  defp session_refs(rows), do: for(%{session_id: id} <- rows, id, do: {:session, id})

  # The bare page with the focused tool kept: what "clear" returns to, and
  # what every chip's ✕ patches relative to, so taking a filter off never
  # loses the tool a reader drilled in on.
  defp clear_path(tool, usage),
    do:
      ~p"/agents/composition?#{Enum.reject([tool: tool, usage: usage], fn {_key, value} -> is_nil(value) end)}"

  defp with_tool(params, socket) do
    params
    |> Map.delete("usage_page")
    |> put_focus("tool", socket.assigns.tool)
    |> put_focus("usage", socket.assigns.usage)
    |> with_via(socket.assigns.via)
  end

  defp put_focus(params, _key, nil), do: params
  defp put_focus(params, key, value), do: Map.put(params, key, value)

  defp positive_page(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page > 0 -> page
      _ -> 1
    end
  end

  defp positive_page(_), do: 1

  defp close_usage_href(assigns) do
    params = assigns |> scope_params() |> put_focus("tool", assigns.tool)
    ~p"/agents/composition?#{params}"
  end

  defp close_tool_href(assigns) do
    params = assigns |> scope_params() |> put_focus("usage", assigns.usage)
    ~p"/agents/composition?#{params}"
  end

  defp usage_href(assigns, key, page \\ 1) do
    params =
      assigns
      |> scope_params()
      |> put_focus("tool", assigns.tool)
      |> Map.put("usage", key)
      |> Map.put("usage_page", page)

    ~p"/agents/composition?#{params}" <> "#composition-usage-detail"
  end

  defp widen_href(assigns) do
    params =
      assigns
      |> scope_params()
      |> Map.drop(["from", "to"])
      |> Map.put("window", "month")
      |> put_focus("tool", assigns.tool)
      |> put_focus("usage", assigns.usage)

    ~p"/agents/composition?#{params}"
  end

  # The scope as link params — the filter, spelled by the codec.
  defp scope_params(assigns),
    do: assigns.filter |> Filters.encode(@filter_opts) |> with_via(assigns.via)

  defp with_via(params, nil), do: params
  defp with_via(params, via), do: Map.put(params, "via", Atom.to_string(via))

  # "Open in Data Explorer" for the buckets and the tool breakdown: the page's
  # request filter moved onto attributions, whose tokens both tables sum. A
  # clause attributions cannot be narrowed by (a person, a unit) makes the
  # link say so rather than open a wider population.
  defp buckets_link(filter) do
    {attributions, dropped} = ExploreLink.retarget(filter, :attributions)

    %{
      spec:
        ExploreLink.spec(attributions, ["bucket"], [%{"sum" => "tokens"}], %{
          "order_by" => [%{"sum_tokens" => "desc"}]
        }),
      dropped: dropped
    }
  end

  defp tools_link(filter) do
    {attributions, dropped} = ExploreLink.retarget(filter, :attributions)
    attributions = Filter.put(attributions, {:tool_name, :exists, true})

    %{
      spec:
        ExploreLink.spec(attributions, ["tool_name", "bucket"], [%{"sum" => "tokens"}], %{
          "order_by" => [%{"sum_tokens" => "desc"}]
        }),
      dropped: dropped
    }
  end

  defp scope(socket), do: [filter: socket.assigns.filter]

  # A bucket row re-filters this page (ADR-0064: same-page re-filters stay
  # `patch`): the row's bucket joins the scope's `bucket` chips, or leaves
  # them when it is already one, so the row reads as the chip it toggles.
  defp bucket_patch(assigns, key) do
    filter = assigns.filter
    selected = bucket_values(filter)

    narrowed =
      if key in selected,
        do: Filter.without_value(filter, :bucket, key),
        else:
          filter
          |> Filter.drop(:bucket)
          |> Filter.put({:bucket, :in, Enum.sort([key | selected])})

    path = clear_path(assigns.tool, assigns.usage)
    Filters.link(path, narrowed, Keyword.put(@filter_opts, :via, assigns.via))
  end

  defp bucket_values(filter) do
    filter
    |> Filter.clauses()
    |> Enum.flat_map(fn
      {:bucket, :eq, value} -> [value]
      {:bucket, :in, values} -> values
      _other -> []
    end)
  end

  # One row per named tool, its buckets folded in: "Bash" is one thing to a
  # reader even when its tokens sit as calls in one bucket and results in
  # another, and per-name is the grain the drill-down answers at.
  defp tools(breakdown) do
    breakdown.buckets
    |> Enum.flat_map(fn bucket ->
      Enum.map(
        bucket.children,
        &%{
          bucket: bucket.label,
          name: &1.name,
          tokens: &1.tokens,
          exact_tokens: &1.exact_tokens
        }
      )
    end)
    |> Enum.group_by(& &1.name)
    |> Enum.map(fn {name, parts} ->
      %{
        name: name,
        tokens: parts |> Enum.map(& &1.tokens) |> Enum.sum(),
        exact_tokens: parts |> Enum.map(& &1.exact_tokens) |> Enum.sum(),
        parts: Enum.sort_by(parts, &(-&1.tokens))
      }
    end)
    |> Enum.sort_by(&(-&1.tokens))
  end

  # A link from before the tiers were split names cache reads `cached`.
  defp usage_key("cached"), do: "cache_read"
  defp usage_key(key), do: if(key in Composition.usage_keys(), do: key)

  # One part's token count for the tier bar; unknown stays nil, never zero.
  defp usage_tokens(parts, key) do
    case Enum.find(parts, &(&1.key == key)) do
      %{tokens: tokens} -> tokens
      nil -> nil
    end
  end

  # The bars are the additive parts. Input is the sum of the first three,
  # so drawing it beside them would count input twice.
  defp usage_bars(parts, field, assigns),
    do:
      Enum.map(
        Enum.filter(parts, &(&1.role == :part)),
        &%{
          label: &1.label,
          value: Map.get(&1, field),
          drill: usage_href(assigns, &1.key)
        }
      )

  defp usage_coverage(%{tokens: nil}), do: "Unknown meter"
  defp usage_coverage(%{usd: nil}), do: "Unknown price"
  defp usage_coverage(%{priced_tokens: nil}), do: "Unknown priced coverage"

  defp usage_coverage(%{tokens: tokens, priced_tokens: priced}) when priced < tokens,
    do: "Partially priced"

  defp usage_coverage(_row), do: "Metered and priced"

  # The breakdown panel's rows for the buckets: dollars from the spend
  # allocation, tokens from the breakdown. A bucket whose tokens have no price
  # is `unpriced`, never a dollar.
  defp bucket_parts(breakdown, spend, ctx) do
    Enum.map(breakdown.buckets, fn bucket ->
      priced = bucket_spend(spend, bucket.key)

      %{
        label: bucket.label,
        key: bucket.key,
        value: priced.usd,
        tokens: bucket.tokens,
        unpriced: is_nil(priced.usd) and priced.unpriced_tokens > 0,
        drill: bucket_patch(ctx, bucket.key)
      }
    end)
  end

  defp agent_parts(rows),
    do: Enum.map(rows, &%{label: &1.kind, key: &1.kind, value: &1.tokens})

  defp agent_count(rows), do: rows |> Enum.map(& &1.agents) |> Enum.sum()

  # Skills are owned by the Skills tab: each named row drills to its page there.
  defp skill_parts(rows, filter) do
    for %{name: name} = slice <- rows, name do
      %{
        label: name,
        key: name,
        value: slice.tokens,
        kind: invocation_kind(slice.kind),
        drill: if(slice.kind == "skill", do: SkillsLive.skill_path(name, filter))
      }
    end
  end

  defp skills_link(filter),
    do: Filters.link(~p"/agents/skills", filter, elem(SkillsLive.filter_spec(), 1))

  # priced subtotal, as `SkillsLive.estimated_spend/1` draws it in the bucket
  # table); a subtotal with nothing priced reads `UNPRICED` and needs no count.
  defp unpriced_hint(%{total_usd: usd, unpriced_tokens: tokens})
       when not is_nil(usd) and tokens > 0,
       do: "#{delimit(tokens)} unpriced tokens"

  defp unpriced_hint(_spend), do: nil

  # A bucket row carries its estimated spend, so a new estimate is a new row.
  defp bucket_rows(buckets, spend),
    do: Enum.map(buckets, &Map.put(&1, :spend, bucket_spend(spend, &1.key)))

  # What a drill on this page carries besides the rows: a change redraws them.
  defp drill_context(filter, tool, usage, via),
    do: %{filter: filter, tool: tool, usage: usage, via: via}

  defp bucket_spend(spend, key),
    do: Enum.find(spend.buckets, &(&1.key == key)) || %{usd: nil, unpriced_tokens: 0}

  defp toggle(set, key) do
    if MapSet.member?(set, key), do: MapSet.delete(set, key), else: MapSet.put(set, key)
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:composition}
      filter={@filter}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="Composition"
          scope={scope_line(@filter, @breakdown, @read_at)}
          ask={%{page: "Composition", window: Filters.window_short(@filter)}}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:info label="About composition">
            What every attributed token was, across all sessions in the window.
          </:info>
        </.page_heading>

        <AsyncRead.status id="composition" loading={@loading?} label="composition" />
      </div>
      <Layouts.page_tabs active={:composition} filter={@filter} current_scope={@current_scope} />

      <.filter_bar
        id="composition-filters"
        primary={[:bucket, :model, :backend, :principal, :org_unit]}
        dims={@dims}
        filter={@filter}
        opts={@filter_opts}
        options={@options}
        presets={@presets}
      />

      <%!--
        Every figure below is the chips' slice only — and a dimension this
        page cannot apply is an ignored chip, never a silent whole.
      --%>
      <.scope_banner
        filter={@filter}
        opts={@filter_opts}
        via={@via}
        clear={@clear}
        options={@options}
      />

      <div
        :if={@breakdown && @breakdown.total > 0}
        id="composition-figures"
        class="ix-stats"
      >
        <.token_tile
          id="composition-tokens"
          icon="hero-cube-transparent"
          tone={:hero}
          input={usage_tokens(@usage_parts, "input")}
          output={usage_tokens(@usage_parts, "output")}
          cache_read={usage_tokens(@usage_parts, "cache_read")}
        >
          <:info label="About provider tokens">
            Input, then output, over the whole requests that carry attributed content in this scope.
          </:info>
        </.token_tile>
        <%!-- drill: none — the panels below break these figures down --%>
        <.stat
          id="composition-spend"
          label={SkillsLive.estimated_spend_label()}
          icon="hero-banknotes"
          hint={unpriced_hint(@composition_spend)}
          estimated
        >
          <.money
            amount={@composition_spend.total_usd}
            unpriced={
              SkillsLive.unpriced_all?(%{
                usd: @composition_spend.total_usd,
                unpriced_tokens: @composition_spend.unpriced_tokens
              })
            }
            estimated
          />
          <:info label="About estimated spend">
            Attributed tokens at each request's recorded tier prices. An estimate, not an invoice.
          </:info>
        </.stat>
        <.stat id="composition-tool-count" label="Tools" icon="hero-wrench">
          <.metric_number value={length(@tools)} />
        </.stat>
        <.stat id="composition-agent-count" label="Agents" icon="hero-cpu-chip">
          <.metric_number value={agent_count(@by_agent)} />
        </.stat>
      </div>

      <%!--
        The `?tool=` landing: one tool, in full. Deliberately its own panel
        rather than a pre-opened row in the paginated table below — a landing
        that depends on which page a tool ranks on sometimes shows nothing.
      --%>
      <.panel
        :if={@tool_focus}
        id="composition-tool-focus"
        title={"Tool: #{@tool_focus.name}"}
        subtitle="Under the scope above"
      >
        <:info label="About the tool focus">
          Everything this tool's tokens were, and the sessions they sat in.
        </:info>
        <:actions>
          <.link
            patch={close_tool_href(%{filter: @filter, via: @via, usage: @usage})}
            id="tool-focus-clear"
            class="btn btn-ghost btn-xs"
          >
            Clear
          </.link>
        </:actions>

        <div
          :if={@tool_focus.detail.total_tokens == 0}
          class="px-4 py-6 text-sm text-base-content/60"
        >
          No attributed tokens for this tool in this scope — a different window or model may
          carry them.
        </div>

        <div :if={@tool_focus.detail.total_tokens > 0}>
          <div
            id="tool-focus-summary"
            class="flex flex-wrap items-center gap-x-4 gap-y-1 border-b border-base-300 px-4 py-2 text-sm"
          >
            <span class="font-medium">{delimit(@tool_focus.detail.total_tokens)} tokens</span>
            <span class="text-base-content/60">
              {percent_of(@tool_focus.detail.total_tokens, @breakdown.total)} of everything attributed
            </span>
            <span class="text-base-content/60">
              {@tool_focus.detail.total_sessions} session(s)
            </span>
            <%!--
              What the tokens are, and how much of each was *measured* rather
              than apportioned by character length. A component sitting at 0%
              measured is the whole reason `mix ixway.enrich` exists, so the
              number belongs next to the tokens it qualifies, not in a
              footnote on another page.
            --%>
            <span
              :for={part <- (@tool_focus.summary && @tool_focus.summary.parts) || []}
              id={"tool-focus-part-#{String.replace(part.bucket, " ", "-")}"}
              class="text-xs text-base-content/60"
            >
              {part.bucket} {delimit(part.tokens)}
              <span
                class="text-base-content/60"
                title="Share measured from a count the provider reported, rather than estimated from each piece's size"
              >
                ({percent_of(part.exact_tokens, part.tokens)} measured)
              </span>
            </span>
          </div>

          <div class="overflow-x-auto">
            <%!-- sort: none — a conservation list, ordered by tokens with an elided tail --%>
            <table id="tool-focus-sessions" class="table table-sm">
              <thead>
                <tr>
                  <th>Session</th>
                  <th>Calls</th>
                  <th class="text-right">{Terms.measure(:attributed_tokens)}</th>
                  <th class="text-right">Share of tool</th>
                </tr>
              </thead>
              <tbody>
                <tr
                  :for={session <- @tool_focus.detail.sessions}
                  id={"tool-focus-session-#{session.session_id || "none"}"}
                  class="hover:bg-base-200/50"
                >
                  <td>
                    <.short_id
                      :if={session.session_id}
                      value={session.asserted_key || session.session_id}
                      length={12}
                      href={session_href(session.session_id, @tool_focus.detail.admitted)}
                      row_link
                    />
                    <span :if={is_nil(session.session_id)} class="text-base-content/60">
                      outside any session
                    </span>
                  </td>
                  <td class="text-xs text-base-content/60">
                    <span :if={session.calls > 0}>
                      {session.calls} call(s)<span :if={session.errors > 0}>, {session.errors} failed</span><span
                        :if={Map.get(session, :unknown, 0) > 0}
                        title="These calls returned a result whose success or failure the harness did not state."
                      >, {session.unknown} outcome unknown</span>
                    </span>
                    <span :if={session.calls == 0} class="text-base-content/60">
                      no paired calls
                    </span>
                  </td>
                  <td class="text-right"><.token_count count={session.tokens} /></td>
                  <td class="text-right tabular-nums">
                    {percent_of(session.tokens, @tool_focus.detail.total_tokens)}
                  </td>
                </tr>
                <tr :if={@tool_focus.detail.elided} class="text-xs text-base-content/60">
                  <td>… {@tool_focus.detail.elided.count} more session(s)</td>
                  <td></td>
                  <td class="text-right">
                    <.token_count count={@tool_focus.detail.elided.tokens} />
                  </td>
                  <td></td>
                </tr>
              </tbody>
            </table>
          </div>

          <%!--
            The sampled call tier's labels, landing where the drill-down
            reader is looking: what this tool's largest labeled calls were
            actually doing.
          --%>
          <div :if={@tool_focus.intents != []} class="border-t border-base-300">
            <div class="px-4 pt-3 text-sm font-medium">
              What the largest labeled calls were doing
            </div>
            <%!--
              The largest labeled calls, ranked by tokens. A row opens the
              turn this call sat in, with the call's own detail open on it —
              not the session's flame graph. The reader asked what one call
              was doing; the answer is the work around it, and the row where
              its result and its intent sit side by side. A call whose turn
              was nilified by a reingest still has the call address.
            --%>
            <.call_intents_table
              rows={@tool_focus.intents}
              admitted={@tool_focus.intents_admitted}
            />
          </div>
          <%!--
            Why there are none is a question about configuration — labeling
            off, coverage sampled, or not reached yet — and `IxwayWeb.Labeling`
            answers it the same way every other page does.
          --%>
          <p
            :if={@tool_focus.intents_hidden?}
            id="composition-call-intents-hidden"
            class="border-t border-base-300 px-4 py-3 text-sm text-base-content/60"
          >
            Call summaries need content access and visible prose (query.prose_visible).
          </p>
          <Labeling.notice
            :if={@tool_focus.intents == [] and not @tool_focus.intents_hidden?}
            reader={@reader}
            id="composition-call-intents-empty"
            topic={:calls_pending}
            state={@labeling}
            variant="plain"
            class="border-t border-base-300 px-4 py-3 text-sm text-base-content/60"
          />

          <%!--
            The same attribution rows the breakdown counts for this tool,
            split by the labeled activity of the turn each sat in. Conserves
            against the total above; the unlabeled row is the coverage meter.
          --%>
          <div class="border-t border-base-300">
            <div class="flex items-center gap-1 px-4 pt-3 text-sm font-medium">
              Tokens by activity
              <.info label="About the unlabeled row">
                The unlabeled row is the label-coverage meter: tokens whose turn no label has
                reached yet, or that sit in no turn at all (tool definitions).
              </.info>
            </div>
            <%!--
              A split that conserves against the tool total, in its read
              order. A row is the turns that called this tool while doing
              that — `/turns` narrowed to the tool and the activity under
              this scope. The unlabeled row has no turn to land on, and each
              of its cells is muted.
            --%>
            <.activity_split_table
              tool_focus={@tool_focus}
              reader={@reader}
              filter={@filter}
              drill_key={drill_context(@filter, @tool, @usage, @via)}
            />
          </div>
        </div>
      </.panel>

      <AsyncRead.failed id="composition-failed" failed={@failed} label="composition" />

      <div
        :if={@breakdown == nil and not @failed}
        id="composition-skeleton"
        class="space-y-2"
        role="status"
      >
        <span class="sr-only">Loading composition…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
        <span class="ix-skel"></span>
      </div>
      <div :if={@breakdown && @loading?} class="ix-pending-bar" role="status">
        <span class="sr-only">Refreshing</span>
      </div>

      <div :if={@breakdown && @breakdown.total == 0} id="composition-empty">
        <.empty_state reason={:window} title="Nothing analysed in this window">
          Requests appear here once analysed.
          <.link
            id="composition-widen"
            patch={widen_href(%{filter: @filter, tool: @tool, via: @via, usage: @usage})}
            class="link"
          >
            Show 30 days
          </.link>
        </.empty_state>
      </div>

      <div class="grid min-w-0 gap-4 xl:grid-cols-2">
        <.panel
          :if={@breakdown && @breakdown.total > 0}
          viz="composition-usage-viz"
          title="Input, output and cache"
          subtitle="Provider usage · spend by price tier"
        >
          <:info label="About provider usage">
            Whole requests with attributed content in this scope. Input is uncached input plus cache
            reads plus cache writes. Chart parts open that tier's request evidence. Missing meters or
            prices stay unknown.
          </:info>
          <.viz panel_toggle id="composition-usage-viz">
            <:chart>
              <Charts.bar
                id="composition-usage-cost"
                rows={usage_bars(@usage_parts, :usd, drill_context(@filter, @tool, @usage, @via))}
                unit={:usd}
                label="Spend by price tier"
              />
            </:chart>
            <:tokens>
              <.tier_bar
                id="composition-usage-tokens"
                heading={Terms.measure(:billed_tokens)}
                label="Provider tokens by usage type"
                uncached_input={usage_tokens(@usage_parts, "uncached_input")}
                cache_read={usage_tokens(@usage_parts, "cache_read")}
                cache_write={usage_tokens(@usage_parts, "cache_write")}
                output={usage_tokens(@usage_parts, "output")}
              />
              <nav
                id="composition-usage-evidence"
                class="mt-2 flex flex-wrap gap-x-4 gap-y-1 text-sm"
                aria-label="Open a tier's request evidence"
              >
                <.link
                  :for={part <- Enum.filter(@usage_parts, &(&1.role == :part))}
                  id={"usage-open-#{part.key}"}
                  navigate={usage_href(drill_context(@filter, @tool, @usage, @via), part.key)}
                  class="link"
                >
                  {part.label} requests
                </.link>
              </nav>
            </:tokens>
            <:table>
              <%!-- drill: none — a usage tier is a meter on a request, not a request population --%>
              <.usage_table rows={@usage_parts} />
            </:table>
          </.viz>
        </.panel>

        <Breakdown.breakdown
          :if={@breakdown && @breakdown.total > 0}
          id="composition-buckets"
          title="Tokens by bucket"
          subtitle="Parts sum to the total"
          label={"#{SkillsLive.estimated_spend_label()} by content bucket"}
          token_label="Attributed tokens by content bucket"
          rows={
            bucket_parts(@breakdown, @composition_spend, drill_context(@filter, @tool, @usage, @via))
          }
          unit={:usd}
          estimated
          token_total={@breakdown.total}
          caption="estimated"
          colors={@bucket_colors}
          heading="Bucket"
          measure={SkillsLive.estimated_spend_label()}
          token_measure={Terms.measure(:attributed_tokens)}
        >
          <:info label="About buckets">
            Every live attribution lands in exactly one bucket. The parts sum to the total; that is
            checked, not assumed. Spend is an estimate allocated from recorded input/output tier
            prices using attribution weights; cache replay is outside this allocation.
          </:info>
          <:actions>
            <.explore_link
              id="composition-buckets-explore"
              filter={@filter}
              spec={@explore.buckets.spec}
              dropped={@explore.buckets.dropped}
            />
          </:actions>
          <:table>
            <%!--
              The bucket is a chip of this page: its name patches the
              scope to that bucket (or takes the chip off again), and the
              banner says so.
            --%>
            <.buckets_table
              rows={bucket_rows(@breakdown.buckets, @composition_spend)}
              page_key={
                {drill_context(@filter, @tool, @usage, @via), @breakdown.buckets, @composition_spend}
              }
              total={@breakdown.total}
              filter={@filter}
              tool={@tool}
              usage={@usage}
              via={@via}
            />
          </:table>
        </Breakdown.breakdown>
      </div>

      <section :if={@usage} id="composition-usage-detail">
        <div
          id="composition-usage-detail-start"
          tabindex="-1"
          class="h-px"
          aria-label="Selected provider tier evidence"
        >
        </div>
        <div :if={@loading?} class="p-4" role="status">
          <span class="sr-only">Loading selected tier evidence</span><span class="ix-skel"></span>
        </div>
        <.panel
          :if={@usage_detail}
          id="composition-usage-detail-panel"
          phx-mounted={JS.focus(to: "#composition-usage-detail-start")}
          title={"#{@usage_detail.label} · provider tier evidence"}
          subtitle="Requests matching the chart filters"
        >
          <:actions>
            <.link
              id="usage-detail-close"
              patch={close_usage_href(%{filter: @filter, via: @via, tool: @tool})}
              class="btn btn-sm btn-ghost"
            >Close</.link>
          </:actions>
          <:info label="About tier evidence">
            The same request population as the selected usage part, including zero and unknown meters.
            Input is uncached input plus cache reads plus cache writes. Money is the recorded
            spend for the selected tier, not allocated attribution spend. Missing or partial prices remain identified.
          </:info>
          <div class="px-4 py-3 text-sm" id="composition-usage-detail-summary">
            <% part = Enum.find(@usage_parts, &(&1.key == @usage_detail.key)) %>
            <.token_count count={part.tokens} /> tokens ·
            <.money
              amount={part.usd}
              unpriced_count={part.unpriced}
            />
            spend · {delimit(part.requests)} requests · {delimit(part.unknown_tokens)} unknown meters · {delimit(
              part.unpriced
            )} incompletely priced
          </div>
          <div class="overflow-x-auto">
            <%!-- sort: none — newest request first; the database pages this exact scoped population --%>
            <table id="composition-usage-detail-table" class="table table-sm" data-pagination="server">
              <thead>
                <tr>
                  <th>Request</th><th>Time</th><th>Model / backend</th><th class="text-right">
                    Selected tier tokens
                  </th><th class="text-right">{Terms.measure(:cost)}</th><th>Coverage</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={row <- @usage_detail.rows} id={"usage-request-#{row.id}"}>
                  <td>
                    <.link
                      data-row-link
                      navigate={Drill.to({:request, row.id}, %{via: :composition})}
                      class="link link-hover font-mono"
                    >{row.id}</.link>
                  </td>
                  <td title={TimeText.format(row.at, :second)}>{TimeText.display(row.at, :short)}</td><td>
                    <span class="font-mono">{row.model || "—"}</span> · {row.backend || "—"}
                  </td>
                  <td class="text-right"><.token_count count={row.tokens} /></td><td class="text-right">
                    <.money amount={row.usd} unit />
                  </td>
                  <td>{usage_coverage(row)}</td>
                </tr>
              </tbody>
            </table>
          </div>
          <nav
            :if={@usage_detail.pages > 1}
            class="flex flex-wrap items-center justify-between gap-2 px-4 py-3"
            aria-label="Tier evidence pages"
          >
            <.link
              :if={@usage_detail.page > 1}
              id="usage-detail-previous"
              patch={
                usage_href(
                  %{filter: @filter, via: @via, tool: @tool},
                  @usage_detail.key,
                  @usage_detail.page - 1
                )
              }
              class="btn btn-sm btn-ghost"
            >Previous</.link>
            <span>Page {@usage_detail.page} of {@usage_detail.pages} · {@usage_detail.total} requests</span>
            <.link
              :if={@usage_detail.page < @usage_detail.pages}
              id="usage-detail-next"
              patch={
                usage_href(
                  %{filter: @filter, via: @via, tool: @tool},
                  @usage_detail.key,
                  @usage_detail.page + 1
                )
              }
              class="btn btn-sm btn-ghost"
            >Next</.link>
          </nav>
        </.panel>
      </section>

      <div :if={@breakdown && @breakdown.total > 0} class="grid min-w-0 gap-4 xl:grid-cols-2">
        <%!--
          Who consumed it — the split the buckets cannot show, because a
          subagent's system prompt and a main loop's land in the same bucket.
        --%>
        <Breakdown.breakdown
          id="composition-agent-kinds"
          title="Tokens by agent kind"
          subtitle="Main loops and subagents"
          rows={agent_parts(@by_agent)}
          unit={:tokens}
          total={@breakdown.total}
          caption="tokens"
          heading="Kind"
          measure={Terms.measure(:attributed_tokens)}
        >
          <:info label="About agents">
            Main loops, the subagents they spawned, and attributions outside any thread. Sums to
            the same total.
          </:info>
          <:table>
            <%!-- drill: none — an agent kind is a derived grouping no page can filter by; the tool breakdown beneath carries the drill into sessions --%>
            <.agents_table rows={@by_agent} total={@breakdown.total} />
          </:table>
        </Breakdown.breakdown>

        <%!--
          What it ran under (ADR-0289). The Skills tab owns per-skill
          figures; this is the one pointer to it, each skill a drill. Hidden
          when nothing is attributed, so a gateway without the data shows no
          panel that implies it should.
        --%>
        <section
          :if={Enum.any?(@by_invocation, & &1.name)}
          id="composition-activations"
          class="min-w-0"
        >
          <Breakdown.breakdown
            id="composition-skills"
            panel_id="composition-invocations-panel"
            title="Tokens by skill"
            subtitle="Tool calls and skill text only"
            rows={skill_parts(@by_invocation, @filter)}
            unit={:tokens}
            total={@breakdown.total}
            caption="tokens"
            heading="Skill or workflow"
            measure={Terms.measure(:attributed_tokens)}
            columns={[%{label: "Kind", field: :kind}]}
          >
            <:info label="About skills and workflows">
              Tokens of the tool calls that ran under each skill, workflow or agent type, plus the
              text a skill injected. The rest, such as the model's own output, is the remainder.
              Spend, errors and people are on the Skills tab.
            </:info>
            <:actions>
              <.link id="composition-skills-link" navigate={skills_link(@filter)} class="link text-sm">
                All skills
              </.link>
            </:actions>
          </Breakdown.breakdown>
        </section>
      </div>

      <%!--
        One row per tool, its buckets folded in. Expanding a row is the
        "why is this so big" answer: the sessions its tokens sat in, each a
        link to that conversation's own page.
      --%>
      <.tool_breakdown
        :if={@tools != []}
        tools={@tools}
        open_tools={@open_tools}
        tool_details={@tool_details}
        total={@breakdown.total}
        explore={@explore}
        filter={@filter}
        scope_params={scope_params(%{filter: @filter, via: @via})}
        sort={@sorts["tools"]}
        paging={@paging["tools"]}
      />
    </Layouts.app>
    """
  end

  attr :rows, :list, required: true
  attr :page_key, :any, required: true
  attr :total, :integer, required: true
  attr :filter, Filter, required: true
  attr :tool, :any, required: true
  attr :usage, :any, required: true
  attr :via, :any, required: true

  defp buckets_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="composition-buckets"
      rows={@rows}
      page_key={@page_key}
      row_id={& &1.key}
      row_drill={&bucket_patch(drill_context(@filter, @tool, @usage, @via), &1.key)}
      row_patch
    >
      <:col :let={bucket} label="Bucket" sort={:label} class="font-medium">
        {bucket.label}
      </:col>
      <:col :let={bucket} label={Terms.measure(:attributed_tokens)} sort={:tokens} align="right">
        <.token_count count={bucket.tokens} />
      </:col>
      <:col :let={bucket} label={SkillsLive.estimated_spend_label()} align="right">
        <SkillsLive.estimated_spend
          usd={bucket.spend.usd}
          unpriced_tokens={bucket.spend.unpriced_tokens}
        />
      </:col>
      <:col :let={bucket} label="Share" align="right" class="tabular-nums">
        {percent_of(bucket.tokens, @total)}
      </:col>
      <:col
        :let={bucket}
        label="Measured exactly"
        sort={&measured_share/1}
        field={:measured}
        align="right"
        class="tabular-nums text-base-content/60"
      >
        {percent_of(bucket.exact_tokens, bucket.tokens)}
      </:col>
    </.live_component>
    """
  end

  attr :rows, :list, required: true
  attr :total, :integer, required: true

  defp agents_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="composition-agents"
      rows={@rows}
      row_id={&String.replace(&1.kind, " ", "-")}
    >
      <:col :let={slice} label="Kind" sort={:kind} class="font-medium">{slice.kind}</:col>
      <:col :let={slice} label="Agents" sort={:agents} align="right" class="tabular-nums">
        <.metric_number value={slice.agents} />
      </:col>
      <:col :let={slice} label={Terms.measure(:attributed_tokens)} sort={:tokens} align="right">
        <.token_count count={slice.tokens} />
      </:col>
      <:col :let={slice} label="Share" align="right" class="tabular-nums">
        {percent_of(slice.tokens, @total)}
      </:col>
    </.live_component>
    """
  end

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
