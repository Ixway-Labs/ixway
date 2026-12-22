defmodule IxwayWeb.OutputLive.Index do
  @moduledoc """
  Every durable output, one row each — the Insights ledger promoted to a
  page (ADR-0067 §7.3), on the same `EntityIndex` shape as `/turns`
  (ADR-0067 R7): route, `handle_params`, a `%Filter{}`, the filter bar,
  drill cells, a pager.

  ## The filter is the URL

  Window (on the output's own `observed_at`), kind, repository, key,
  person, unit, confidence, resolution state, session and id — read by
  `IxwayWeb.Filters`, applied by `Ixway.Observe.Outputs.Explorer.list/2`
  on the `:outputs` bindings. A badge re-filters this page; the locator
  opens the output's own page; the session cell opens the producing turn
  on its timeline.

  ## Grouping is a way of reading, not a filter

  List or by repository — an assign, never the URL, like sort and page.
  The pull request grouping lives in its own panel (`Explorer.pull_requests/1`:
  commits on the same branch or repository, observed before the PR opened — a
  reading of the session, never the repository's answer).

  ## The gate

  A `principal=` the visibility gate refuses is parked as an ignored chip
  with its reason and the page lists the wider scope, as `/workforce`
  does; on a named person's rows the free-text title is prose and is
  withheld unless narratives are on (ADR-0066). A locator links out only
  when the instance-wide `outputs.external_links` setting is on (off by
  default); otherwise it is quoted.

  ## Content disclosure

  A locator and a title are read from what was said: a pull-request URL or
  a commit subject names the repository and the work. A reader without
  content access (`Filters.assign_reader_dims/3`) gets every row with its
  locator, title and link withheld (`disclose/2`), in the list, the
  pull-request views and the work-product ledger's output column, as the
  output's own page already does. The kind, confidence, session and time
  stay.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  alias Ixway.Observe.Extract.{Insights, Taxonomy}
  alias Ixway.Observe.Outputs.Explorer
  alias Ixway.Org
  alias Ixway.Org.Gate
  alias Ixway.Query.Filter
  alias IxwayWeb.{AccessPolicy, Charts, Drill, Filters, Pagination, PersonProse}
  alias IxwayWeb.OutputLive.Ledger
  alias IxwayWeb.{ScopeLine, Terms, TimeText}

  @dims [
          :window,
          :kind,
          :repository,
          :key,
          :org_unit,
          :principal,
          :confidence,
          :resolution,
          :session,
          :id
        ] ++ [:work_repository]
  # `product_kind` and `unanchored` are the work-product ledger's own params:
  # which kind it lists, and whether it lists the rows that have no turn.
  @filter_opts [
    entity: :outputs,
    default_window: :week,
    page_params: ["product_kind", "unanchored"]
  ]
  @page_sizes [10, 25, 50, 100, :all]

  @groupings ~w(list repository)a

  # Grouping by repository names the repository: work context, which needs
  # content access (`Filters.reader_dims/3`).
  defp groupings(true), do: @groupings
  defp groupings(false), do: @groupings -- [:repository]

  defp withdraw_repository_grouping(
         %{assigns: %{content?: false, grouping: :repository}} = socket
       ),
       do: assign(socket, :grouping, :list)

  defp withdraw_repository_grouping(socket), do: socket

  @doc "The dimensions this page reads from its URL."
  @spec dims() :: [atom()]
  def dims, do: @dims

  @doc "The page's filter opts, for a reader that parses its URL the way it does."
  @spec filter_opts() :: keyword()
  def filter_opts, do: @filter_opts

  @doc """
  The page's allowlist and codec options, for a reader that parses its URL
  the way it does — the tab strip, which carries into this page only what
  it reads (`IxwayWeb.Layouts.page_tabs/1`).
  """
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Outputs")
     |> assign(:limit, Explorer.limit())
     |> assign(:grouping, :list)
     |> Filters.assign_reader_dims(@dims, :outputs)
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.org_presets())
     |> assign(:hide_files?, false)
     |> assign(:params, %{})
     |> assign(:product_view, %{kind: nil, unanchored?: false})
     |> assign(:product_paging, Pagination.new(10, @page_sizes))
     |> assign(:expanded_products, MapSet.new())
     |> assign(:panels, nil)
     |> assign(:can_change_narratives, PersonProse.can_change?(socket.assigns[:current_scope]))
     |> assign(:failed, nil)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    gate = Gate.settings()
    socket = Filters.assign_reader_dims(socket, @dims, :outputs)

    {filter, refusal} =
      gate_filter(Filters.parse(params, socket.assigns.dims, @filter_opts), gate)

    outputs = filter |> Explorer.list() |> disclose(socket.assigns.content?)

    {:noreply,
     socket
     |> withdraw_repository_grouping()
     |> assign(:gate, gate)
     |> assign(:refusal, refusal)
     |> assign(:named?, match?({:principal, _id}, Org.scope_of(filter)))
     |> assign(:filter, filter)
     |> assign(:via, Filters.via(params))
     |> assign(:outputs, outputs)
     |> assign(:admitted, admitted(socket, outputs))
     |> assign(:coverage, Explorer.coverage(filter))
     |> assign(:read_at, DateTime.utc_now())
     |> assign(:trend, trend(filter))
     |> assign(:params, params)
     |> assign_product_view(params)
     |> read_panels()}
  end

  # The panels below the lead chart each read the plane grouped, not row by
  # row, and arrive together after the join: the list and the chart do not
  # wait on them, and a refresh keeps the last answer on screen.
  defp read_panels(socket) do
    if connected?(socket) do
      filter = socket.assigns.filter
      outputs = socket.assigns.outputs
      ledger_opts = ledger_opts(socket)
      content? = socket.assigns.content?
      caller = socket.assigns.current_scope

      socket
      |> assign(:failed, nil)
      |> start_async(:panels, fn ->
        pull_requests = filter |> Explorer.pull_requests() |> disclose_groups(content?)
        ledger = ledger_opts |> Insights.product_ledger() |> disclose_ledger(content?)

        %{
          producing: Explorer.producing(filter),
          repositories: if(content?, do: Explorer.repositories(filter), else: []),
          evidence: Explorer.evidence(filter),
          pull_requests: pull_requests,
          roles:
            (pr_ids(pull_requests) ++ Enum.map(outputs, & &1.id))
            |> Enum.uniq()
            |> Explorer.roles(),
          ledger: ledger,
          admitted: panel_admitted(caller, pull_requests, ledger)
        }
      end)
    else
      socket
    end
  end

  # Rows keep their repository and branch so the pull-request grouping still
  # places commits; neither is rendered without content access.
  defp disclose(rows, true), do: rows
  defp disclose(rows, false), do: Enum.map(rows, &withhold/1)

  defp withhold(row), do: Map.merge(row, %{locator: nil, title: nil, href: nil, withheld?: true})

  defp disclose_groups(groups, true), do: groups

  defp disclose_groups(groups, false) do
    Enum.map(groups, fn group ->
      %{
        group
        | pull_request: group.pull_request && withhold(group.pull_request),
          commits: disclose(group.commits, false)
      }
    end)
  end

  defp disclose_ledger(ledger, true), do: ledger

  defp disclose_ledger(ledger, false) do
    Map.update!(ledger, :recent, fn products ->
      Enum.map(products, fn
        %{output: %{} = output} = product ->
          %{product | output: output |> withhold() |> Map.put(:repository, nil)}

        product ->
          product
      end)
    end)
  end

  defp pr_ids(groups) do
    for %{pull_request: %{id: id}} <- groups, do: id
  end

  # The outputs and sessions this page links to, narrowed to those whose page
  # admits the reader (`AccessPolicy.admitted_details/2`): an organisation
  # reader who is not org-wide opens only their own.
  defp admitted(socket, outputs),
    do: AccessPolicy.admitted_details(socket.assigns.current_scope, row_refs(outputs))

  defp panel_admitted(caller, pull_requests, ledger) do
    groups =
      for group <- pull_requests, row <- [group.pull_request | group.commits], row, do: row

    products =
      for product <- ledger.recent,
          ref <- [product.session_id && {:session, product.session_id}, output_ref(product)],
          ref,
          do: ref

    AccessPolicy.admitted_details(caller, row_refs(groups) ++ products)
  end

  defp output_ref(%{output: %{id: id}}), do: {:output, id}
  defp output_ref(_product), do: nil

  defp row_refs(rows) do
    Enum.flat_map(rows, fn row ->
      [{:output, row.id} | if(row.session_id, do: [{:session, row.session_id}], else: [])]
    end)
  end

  @impl true
  def handle_async(:panels, {:ok, panels}, socket),
    do: {:noreply, assign(socket, :panels, panels)}

  def handle_async(:panels, {:exit, {:shutdown, :cancel}}, socket), do: {:noreply, socket}

  def handle_async(:panels, {:exit, reason}, socket),
    do: {:noreply, assign(socket, :failed, reason)}

  # The ledger's own view of the URL: which kind it lists, and whether the
  # rows with no turn are listed. A kind the taxonomy does not name is no
  # kind. Moving to another view returns the ledger to its first page.
  defp assign_product_view(socket, params) do
    kind = params["product_kind"]

    view = %{
      kind: if(kind in Taxonomy.kind_names(), do: kind),
      unanchored?: params["unanchored"] == "1"
    }

    if view == socket.assigns.product_view,
      do: socket,
      else:
        socket
        |> assign(:product_view, view)
        |> assign(:product_paging, Pagination.new(10, @page_sizes))
  end

  defp ledger_opts(%{assigns: assigns}) do
    ledger_page(assigns.product_paging) ++
      [
        filter: ledger_filter(assigns.filter),
        kind: assigns.product_view.kind,
        unanchored: assigns.product_view.unanchored?
      ]
  end

  defp ledger_page(%{per_page: :all}), do: [limit: nil, offset: 0]

  defp ledger_page(%{page: page, per_page: per_page}),
    do: [limit: per_page, offset: (page - 1) * per_page]

  # The ledger is read through the turn that produced each product, on the
  # sessions vocabulary: what carries over from an outputs filter is the
  # window and the key, unit and person. The rest (kind, repository,
  # confidence) describe an output and have no meaning for a label.
  defp ledger_filter(%Filter{} = filter) do
    filter
    |> Filter.clauses()
    |> Enum.filter(fn {field, _op, _value} -> field in [:key, :org_unit, :principal] end)
    |> Enum.reduce(
      %Filter{Filter.new(:sessions) | time_range: filter.time_range},
      &Filter.put(&2, &1)
    )
  end

  # The ledger's own params, set or cleared over the page's current URL.
  defp ledger_path(params, changes) do
    query =
      params
      |> Map.merge(changes)
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    ~p"/outputs?#{query}"
  end

  # A short window has too few weeks to stack: read days, and weeks from a
  # month up. The bucket is shown on the chart's panel.
  @daily_windows [:hour, :day, :week]

  defp trend(%Filter{time_range: %{window: window}} = filter) when window in @daily_windows,
    do: %{bucket: :day, rows: Explorer.trend(filter, :day)}

  defp trend(filter), do: %{bucket: :week, rows: Explorer.trend(filter, :week)}

  # The chart's x axis: every period from the first to the last, so a quiet
  # one is a gap and not a squeeze. Series are per kind, files muted.
  defp stack(%{bucket: bucket, rows: rows}, filter, via) do
    step = if bucket == :week, do: 7, else: 1

    case rows do
      [] ->
        {[], []}

      rows ->
        {first, last} = rows |> Enum.map(& &1.period) |> Enum.min_max(Date)
        x = Date.range(first, last, step) |> Enum.map(&Date.to_iso8601/1)

        series =
          rows
          |> Enum.group_by(& &1.kind)
          |> Enum.sort_by(fn {kind, _} -> kind end)
          |> Enum.map(fn {kind, kind_rows} ->
            href = refilter(filter, :kind, kind, via)

            %{
              key: kind,
              points: Enum.map(kind_rows, &{Date.to_iso8601(&1.period), &1.count, href})
            }
          end)

        {series, x}
    end
  end

  # The same parking `/workforce` does: a refused person is an ignored chip
  # with the reason, never a silent widening.
  defp gate_filter(%Filter{} = filter, gate) do
    case {Org.scope_of(filter), Gate.person_refusal(gate)} do
      {{:principal, id}, refusal} when not is_nil(refusal) ->
        reason = if refusal == :individual_level_off, do: refusal, else: :below_floor

        filter =
          filter
          |> Filter.drop(:principal)
          |> Map.update!(:invalid, &(&1 ++ [%{param: "principal", raw: id, reason: reason}]))

        {filter, refusal}

      _allowed ->
        {filter, nil}
    end
  end

  defp authorized_handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/outputs?#{Filters.to_params(params, socket.assigns.dims, @filter_opts)}"
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/outputs")}

  defp authorized_handle_event("group", %{"by" => by}, socket) do
    grouping =
      Enum.find(groupings(socket.assigns.content?), :list, &(Atom.to_string(&1) == by))

    {:noreply, assign(socket, :grouping, grouping)}
  end

  defp authorized_handle_event("hide_files", _params, socket) do
    {:noreply, update(socket, :hide_files?, &(!&1))}
  end

  # Which product rows a reader has opened: how one person is reading the
  # page, not what it is showing, so an assign and not the URL.
  defp authorized_handle_event("toggle_product", %{"id" => id}, socket) do
    expanded = socket.assigns.expanded_products

    {:noreply,
     assign(
       socket,
       :expanded_products,
       if(MapSet.member?(expanded, id),
         do: MapSet.delete(expanded, id),
         else: MapSet.put(expanded, id)
       )
     )}
  end

  # The ledger pages its query, not memory: moving its pager re-reads one
  # page, a small indexed read.
  defp authorized_handle_event("paginate", %{"table" => "products", "page" => page}, socket) do
    {:noreply,
     socket |> update(:product_paging, &Pagination.to_page(&1, page)) |> reread_ledger()}
  end

  defp authorized_handle_event("page_size", %{"table" => "products", "per_page" => size}, socket) do
    {:noreply, socket |> update(:product_paging, &Pagination.resize(&1, size)) |> reread_ledger()}
  end

  defp reread_ledger(%{assigns: %{panels: nil}} = socket), do: socket

  defp reread_ledger(socket) do
    ledger =
      socket
      |> ledger_opts()
      |> Insights.product_ledger()
      |> disclose_ledger(socket.assigns.content?)

    update(socket, :panels, fn panels ->
      %{
        panels
        | ledger: ledger,
          admitted: panel_admitted(socket.assigns.current_scope, panels.pull_requests, ledger)
      }
    end)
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
      active={:outputs}
      filter={@filter}
    >
      <.page_heading
        title="Outputs"
        id="outputs-live"
        scope={scope_line(@filter, @coverage, @filter_opts, @read_at)}
        ask={%{page: "Outputs", window: Filters.window_short(@filter)}}
        current_scope={@current_scope}
        views={@saved_views}
      >
        <:info label="About outputs">
          Durable outputs minted from tool results: commits, pull requests, merges, files and
          deployments.
        </:info>
      </.page_heading>
      <Layouts.page_tabs active={:outputs} filter={@filter} />

      <.filter_bar
        primary={[:kind, :repository, :principal, :org_unit]}
        id="output-filters"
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
        clear={~p"/outputs"}
        options={@options}
      />

      <p :if={@refusal} id="outputs-person-refused" class="text-sm text-warning">
        <.icon name="hero-eye-slash" class="size-4" />
        {refusal_text(@refusal)} — showing the wider scope instead.
      </p>

      <div
        :if={@failed}
        id="outputs-panels-failed"
        role="alert"
        class="alert alert-error alert-soft text-sm"
      >
        <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
        <span>Reading the output panels failed. Reload the page; the server log has the reason.</span>
      </div>

      <div class="grid gap-6 lg:grid-cols-2">
        <.panel
          viz={if @coverage.by_kind != [], do: "outputs-kinds-viz"}
          id="outputs-kinds"
          title="Outputs by kind"
          subtitle={Filters.window_short(@filter)}
        >
          <:info label="About the kind split">
            Outputs by kind, files included. A kind narrows this page.
            <span id="outputs-denominator">
              <span :if={is_nil(@panels)}>The producing turns' cost is still loading.</span>
              <span :if={@panels}>
                {delimit(@panels.producing.turns)} producing {plural(@panels.producing.turns, "turn")} cost
                <.money amount={@panels.producing.cost_usd} />, a count and a sum, never a price per output.
              </span>
            </span>
          </:info>
          <:actions>
            <.link
              :if={sessions_href(@filter, @filter.time_range)}
              id="outputs-sessions-drill"
              navigate={sessions_href(@filter, @filter.time_range)}
              class="link link-hover text-xs"
            >
              {delimit(@coverage.sessions)} {plural(@coverage.sessions, "session")}
            </.link>
            <.link
              :if={workforce_href(@filter)}
              id="outputs-workforce-drill"
              navigate={workforce_href(@filter)}
              class="link link-hover text-xs"
            >
              Workforce view
            </.link>
          </:actions>
          <div :if={@coverage.by_kind == []} class="px-4 py-6 text-sm text-base-content/60">
            No outputs in this window.
          </div>
          <.viz :if={@coverage.by_kind != []} panel_toggle id="outputs-kinds-viz" class="px-4 py-3">
            <:chart>
              <Charts.donut
                id="outputs-kinds-plot"
                unit={:count}
                center
                caption="outputs"
                label="Outputs by kind"
                rows={
                  for k <- @coverage.by_kind,
                      do: %{
                        label: Terms.output_kind(k.kind),
                        value: k.count,
                        drill: refilter(@filter, :kind, k.kind, @via)
                      }
                }
              />
            </:chart>
            <:table>
              <.live_component
                module={IxwayWeb.DataTable}
                id="outputs-kinds-rows"
                rows={@coverage.by_kind}
                row_id={& &1.kind}
                row_drill={&refilter(@filter, :kind, &1.kind, @via)}
                sort={{:count, :desc}}
              >
                <:col :let={row} label="Kind" sort={:kind}>{Terms.output_kind(row.kind)}</:col>
                <:col :let={row} label="Outputs" sort={:count} align="right">
                  {delimit(row.count)}
                </:col>
              </.live_component>
            </:table>
          </.viz>
        </.panel>

        <.panel_skeleton
          :if={is_nil(@panels) and @content?}
          id="outputs-repositories-loading"
          title="Outputs by repository"
        />
        <.panel
          :if={@panels && @content?}
          viz={if @panels.repositories != [], do: "outputs-repositories-viz"}
          id="outputs-repositories"
          title="Outputs by repository"
        >
          <:info label="About the repository split">
            Outputs by the repository their locator resolved to, split by kind. Files written
            rarely resolve one, so the unresolved remainder is shown, not dropped.
          </:info>
          <div :if={@panels.repositories == []} class="px-4 py-6 text-sm text-base-content/60">
            No outputs in this window.
          </div>
          <.viz
            :if={@panels.repositories != []}
            panel_toggle
            id="outputs-repositories-viz"
            class="px-4 py-3"
          >
            <:chart>
              <Charts.bar
                id="outputs-repositories-bars"
                unit={:count}
                label="Outputs by repository"
                rows={repository_bars(@panels.repositories, @filter, @via)}
              />
            </:chart>
            <:table>
              <.live_component
                module={IxwayWeb.DataTable}
                id="outputs-repositories-rows"
                rows={@panels.repositories}
                row_id={&dom_slug(&1.repository)}
                row_drill={&repository_href(&1, @filter, @via)}
                sort={{:total, :desc}}
              >
                <:col :let={row} label="Repository" sort={&(&1.repository || "")} field={:repository}>
                  <span :if={row.repository} class="font-mono text-xs">{row.repository}</span>
                  <span :if={is_nil(row.repository)} class="text-base-content/60">
                    no repository resolved
                  </span>
                </:col>
                <:col :let={row} label="Kinds">
                  {Enum.map_join(
                    row.kinds,
                    ", ",
                    &"#{&1.count} #{Terms.output_kind(&1.kind, &1.count)}"
                  )}
                </:col>
                <:col
                  :let={row}
                  label="Outputs"
                  sort={:total}
                  align="right"
                  class="tabular-nums"
                >
                  {delimit(row.total)}
                </:col>
              </.live_component>
            </:table>
          </.viz>
        </.panel>
      </div>

      <.outputs_list
        outputs={@outputs}
        shown={shown_outputs(@outputs, @panels, @hide_files?)}
        hide_files?={@hide_files?}
        content?={@content?}
        coverage={@coverage}
        ctx={%{window: @filter.time_range, via: :outputs, admitted: @admitted}}
        filter={@filter}
        filter_opts={@filter_opts}
        gate={@gate}
        can_change_narratives={@can_change_narratives}
        grouping={@grouping}
        limit={@limit}
        named?={@named?}
        via={@via}
      />

      <.panel_skeleton :if={is_nil(@panels)} id="outputs-prs-loading" title="Pull requests" />
      <.panel
        :if={@panels}
        id="outputs-prs"
        title="Pull requests"
        subtitle="Pull request to commits, by role"
      >
        <:info label="About pull requests">
          The commits under each pull request are a reading of the session: the same branch or
          repository, made before the request opened. Not the repository's answer. Roles are what
          the session did to the pull request. Groups use up to {@limit} recent pull requests and
          commits within the filter.
        </:info>
        <div :if={@panels.pull_requests == []} class="px-4 py-6 text-sm text-base-content/60">
          No pull requests or commits in this window.
        </div>
        <%!-- sort: none — newest pull request first, then the commits under none. --%>
        <.live_component
          :if={@panels.pull_requests != []}
          module={IxwayWeb.DataTable}
          id="outputs-prs-table"
          rows={@panels.pull_requests}
          row_id={&((&1.pull_request && &1.pull_request.id) || "none")}
          row_drill={
            &(&1.pull_request &&
                Drill.to({:output, &1.pull_request.id}, panel_ctx(@filter, @panels)))
          }
        >
          <:col :let={group} label="Pull request">
            <span
              :if={group.pull_request}
              id={"outputs-prs-#{group.pull_request.id}-open"}
              class="font-mono text-xs"
            >
              <.output_locator row={group.pull_request} />
            </span>
            <span :if={is_nil(group.pull_request)} class="text-base-content/60">
              Commits under no pull request
            </span>
          </:col>
          <:col :let={group} label="Title">
            <span :if={group.pull_request} class="block truncate">
              {title(group.pull_request, @gate, @named?) || "—"}
            </span>
          </:col>
          <:col :let={group} label="Roles">
            <span
              :for={role <- pr_roles(group, @panels.roles)}
              class="badge badge-ghost badge-sm mr-1"
            >
              {role}
            </span>
          </:col>
          <:col :let={group} label="Commits" width={240}>
            <span class="flex flex-wrap items-center gap-1">
              <%= for commit <- Enum.take(group.commits, 5) do %>
                <% href = Drill.to({:output, commit.id}, panel_ctx(@filter, @panels)) %>
                <.link
                  :if={href}
                  navigate={href}
                  title={commit.locator}
                  class="link link-hover font-mono text-xs"
                >
                  {if commit.locator, do: String.slice(commit.locator, 0, 7), else: "commit"}
                </.link>
                <span :if={!href} title={commit.locator} class="font-mono text-xs">
                  {if commit.locator, do: String.slice(commit.locator, 0, 7), else: "commit"}
                </span>
              <% end %>
              <span :if={length(group.commits) > 5} class="text-xs text-base-content/60">
                +{length(group.commits) - 5} more
              </span>
              <span :if={group.commits == []} class="text-base-content/30">—</span>
            </span>
          </:col>
        </.live_component>
      </.panel>

      <.output_trend trend={@trend} filter={@filter} via={@via} />
      <.panel_skeleton :if={is_nil(@panels)} id="outputs-evidence-loading" title="Evidence quality" />
      <.panel
        :if={@panels}
        id="outputs-evidence"
        title="Evidence quality"
        subtitle="Locator confidence"
      >
        <:info label="About evidence quality">
          Exact: the producer's own result. Inferred: from the tool input or a neighbouring
          line. Reported: stated by the client. Files come from tool input paths, so they are
          inferred by construction. A capture-off key mints no outputs.
        </:info>
        <div :if={@panels.evidence.total == 0} class="px-4 py-6 text-sm text-base-content/60">
          No outputs in this window.
        </div>
        <%!-- sort: none — confidence levels arrive most frequent first. --%>
        <.live_component
          :if={@panels.evidence.total > 0}
          module={IxwayWeb.DataTable}
          id="outputs-evidence-table"
          rows={@panels.evidence.by_confidence}
          row_id={& &1.confidence}
          row_drill={&refilter(@filter, :confidence, &1.confidence, @via)}
          row_patch
        >
          <:col :let={row} label="Confidence">
            <.confidence_badge
              id={"outputs-evidence-#{row.confidence}-link"}
              confidence={row.confidence}
              title={"Only #{row.confidence} outputs"}
            />
          </:col>
          <:col :let={row} label="Outputs" align="right" class="tabular-nums">
            {delimit(row.count)}
          </:col>
          <:col :let={row} label="Share" align="right" class="tabular-nums text-base-content/60">
            {percent_of(row.count, @panels.evidence.total)}
          </:col>
        </.live_component>
        <dl class="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1 border-t border-base-300 px-4 py-3 text-sm">
          <dt class="text-base-content/60">Resolved to a repository</dt>
          <dd id="outputs-evidence-resolved" class="tabular-nums">
            {resolved_share(@panels.evidence)}
          </dd>
          <dt class="text-base-content/60">Keys with capture off</dt>
          <dd id="outputs-evidence-capture-off" class="tabular-nums">
            {delimit(@panels.evidence.capture_off_keys)}
          </dd>
        </dl>
      </.panel>

      <.panel_skeleton
        :if={is_nil(@panels)}
        id="ledger-loading"
        title={Terms.produced(:work_product)}
      />
      <.panel
        :if={@panels}
        id="outputs-work-products"
        title={Terms.produced(:work_product)}
        subtitle="The label's view"
      >
        <:info label="About work products">
          What the labeler recorded as produced. Existence is detector-proven; the labeler only
          titles. A product whose turn was re-derived is unanchored until the next labeling
          pass, so it is held back and counted.
        </:info>
        <Ledger.ledger
          ledger={@panels.ledger}
          product_view={@product_view}
          expanded={@expanded_products}
          products_page={products_page(@panels, @product_paging)}
          path={&ledger_path(@params, &1)}
          ctx={panel_ctx(@filter, @panels)}
          gate={@gate}
          named?={@named?}
        />
      </.panel>
    </Layouts.app>
    """
  end

  defp output_trend(assigns) do
    {series, x} = stack(assigns.trend, assigns.filter, assigns.via)
    assigns = assign(assigns, series: series, x: x)

    ~H"""
    <.panel
      :if={@series != []}
      viz="outputs-trend"
      id="outputs-trend-panel"
      title="Outputs over time"
      subtitle={"Per #{@trend.bucket}, by kind"}
    >
      <:info label="About the output trend">
        Outputs counted by the period they were observed in, over the filter above. Outputs
        with no observed time are in the counts but not in the bars.
      </:info>
      <.viz panel_toggle id="outputs-trend" class="px-4 py-3">
        <:chart>
          <Charts.stacked
            id="outputs-trend-plot"
            series={@series}
            x={@x}
            muted="file"
            unit={:count}
            label={"Outputs per #{@trend.bucket} by kind"}
          />
        </:chart>
        <:table>
          <.live_component
            module={IxwayWeb.DataTable}
            id="outputs-trend-rows"
            rows={@trend.rows}
            row_id={&"#{&1.period}-#{&1.kind}"}
            sort={{:period, :desc}}
          >
            <:col :let={row} label="Period" sort={:period}>
              {Date.to_iso8601(row.period)}
            </:col>
            <:col :let={row} label="Kind" sort={:kind}>{row.kind}</:col>
            <:col
              :let={row}
              label="Outputs"
              sort={:count}
              align="right"
              class="tabular-nums"
            >
              {delimit(row.count)}
            </:col>
          </.live_component>
        </:table>
      </.viz>
    </.panel>
    """
  end

  defp shown_outputs(outputs, panels, hide_files?) do
    roles = if panels, do: panels.roles, else: %{}

    for output <- outputs,
        not hide_files? or output.kind != "file",
        do: Map.put(output, :roles, Map.get(roles, output.id, []))
  end

  # The reason a title is withheld is stated once above the rows, and only
  # when one was: an output with no captured title has nothing to withhold.
  defp outputs_list(assigns) do
    assigns =
      assign(
        assigns,
        :titles_withheld?,
        assigns.named? and
          Enum.any?(
            assigns.shown,
            &(not Map.get(&1, :withheld?, false) and Gate.prose_withheld?(assigns.gate, &1.title))
          )
      )

    ~H"""
    <.panel
      id="outputs-list"
      title="Outputs"
      subtitle={if @coverage.outputs > @limit, do: "Newest #{@limit}", else: "Newest first"}
    >
      <:info label="About the list">
        A row opens the output; a badge narrows this page; the session cell opens the
        producing turn.
      </:info>
      <:actions>
        <button
          id="outputs-hide-files"
          type="button"
          phx-click="hide_files"
          class={["btn btn-xs", @hide_files? && "btn-active"]}
          aria-pressed={to_string(@hide_files?)}
        >
          Hide files
        </button>
        <div id="outputs-grouping" class="join" role="group" aria-label="Group by">
          <button
            :for={{grouping, label} <- grouping_options(@content?)}
            id={"outputs-group-#{grouping}"}
            type="button"
            phx-click="group"
            phx-value-by={grouping}
            class={["btn btn-xs join-item", @grouping == grouping && "btn-active"]}
            aria-pressed={to_string(@grouping == grouping)}
          >
            {label}
          </button>
        </div>
      </:actions>

      <PersonProse.notice
        :if={@titles_withheld?}
        id="outputs-titles-withheld"
        what="Output titles"
        can_change={@can_change_narratives}
        class="px-4 pt-3"
      />
      <div :if={@outputs == []}>
        <.empty_state
          reason={if(Filters.narrowed?(@filter, @filter_opts), do: :filtered, else: :window)}
          title={
            if(Filters.narrowed?(@filter, @filter_opts),
              do: "No outputs match these filters",
              else: "No outputs"
            )
          }
        >
          <span :if={@coverage.outputs == 0 and not Filters.narrowed?(@filter, @filter_opts)}>
            Outputs are minted from tool results while content is retained.
          </span>
          <:action :if={@coverage.outputs == 0 and not Filters.narrowed?(@filter, @filter_opts)}>
            <.link patch={~p"/outputs?window=month"} class="link">Show 30 days</.link>
          </:action>
        </.empty_state>
      </div>

      <%!--
        The locator under the title is the anchor and the row opens the same
        place (ADR-0064 rules 1 and 2); the badges narrow this page in place;
        the session cell opens the producing turn. Output sorts by locator,
        not by title: on a named person's rows the title is gated prose, and
        an order is a disclosure.
      --%>
      <.live_component
        :if={@outputs != [] and @grouping == :list}
        module={IxwayWeb.DataTable}
        id="outputs-table"
        rows={@shown}
        row_id={& &1.id}
        row_drill={&Drill.to({:output, &1.id}, @ctx)}
        sort={{:observed_at, :desc}}
      >
        <:col :let={row} label="Output" sort={& &1.locator} field={:output} width={320}>
          <.output_title row={row} gate={@gate} named?={@named?} />
          <span
            id={"output-#{row.id}-locator"}
            title={row.locator}
            class="block truncate font-mono text-xs"
          >
            <.output_locator row={row} />
          </span>
        </:col>
        <:col :let={row} :if={Enum.any?(@shown, & &1.href)} label="Link" width={72}>
          <.output_external row={row} />
        </:col>
        <:col :let={row} label="Kind" sort={:kind}>
          <.output_kind row={row} filter={@filter} via={@via} />
        </:col>
        <:col :let={row} :if={@content?} label="Repository" sort={:repository}>
          <.output_repository row={row} filter={@filter} via={@via} />
        </:col>
        <:col :let={row} label="Roles" sort={&Enum.join(&1.roles, ",")} field={:roles}>
          <span class="text-xs">{roles_text(row)}</span>
        </:col>
        <:col :let={row} label="Confidence" sort={:confidence}>
          <.output_confidence row={row} filter={@filter} via={@via} />
        </:col>
        <:col
          :let={row}
          label="Session"
          sort={&(&1.asserted_key || &1.session_id)}
          field={:session}
        >
          <.output_session row={row} ctx={@ctx} />
        </:col>
        <:col :let={row} label={Terms.measure(:time)} sort={&observed_key/1} field={:observed_at}>
          <.output_observed row={row} />
        </:col>
      </.live_component>

      <div
        :if={@outputs != [] and @grouping == :repository and @content?}
        id="outputs-by-repository"
      >
        <section
          :for={group <- Explorer.by_repository(@shown)}
          id={"outputs-repository-#{dom_slug(group.repository)}"}
          class="border-t border-base-300 first:border-t-0"
        >
          <h3 class="flex items-baseline gap-2 px-4 pt-3 text-sm font-medium">
            <span :if={group.repository} class="font-mono">{group.repository}</span>
            <span :if={is_nil(group.repository)} class="text-base-content/60">
              no repository resolved
            </span>
            <span class="text-xs font-normal text-base-content/60">
              {length(group.outputs)} {plural(length(group.outputs), "output")}
            </span>
            <.link
              :if={group.repository}
              patch={refilter(@filter, :repository, group.repository, @via)}
              class="link link-hover text-xs font-normal"
              title="Only this repository"
            >
              only
            </.link>
          </h3>
          <div class="overflow-x-auto">
            <.outputs_table
              id={"outputs-repository-#{dom_slug(group.repository)}-table"}
              rows={group.outputs}
              filter={@filter}
              via={@via}
              ctx={@ctx}
              gate={@gate}
              named?={@named?}
              content?={@content?}
            />
          </div>
        </section>
      </div>
    </.panel>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true

  # What a panel shows until its own data arrives.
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

  defp products_page(panels, paging),
    do: Pagination.meta(panels.ledger.matching, paging)

  defp resolved_share(%{total: 0}), do: "—"

  defp resolved_share(%{total: total, resolved_repository: resolved}),
    do: percent_of(resolved, total)

  defp repository_href(%{repository: nil}, _filter, _via), do: nil

  defp repository_href(%{repository: repo}, filter, via),
    do: refilter(filter, :repository, repo, via)

  defp repository_bars(rows, filter, via) do
    for row <- rows do
      %{
        label: row.repository || "no repository resolved",
        value: row.total,
        drill: repository_href(row, filter, via)
      }
    end
  end

  defp pr_roles(%{pull_request: nil}, _roles), do: []
  defp pr_roles(%{pull_request: %{id: id}}, roles), do: Map.get(roles, id, [])

  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :filter, Filter, required: true
  attr :via, :atom, required: true
  attr :ctx, :map, required: true
  attr :gate, Gate, required: true
  attr :named?, :boolean, required: true
  attr :content?, :boolean, required: true

  # The grouped sections' shape: the list's columns, in the group's order.
  # The locator under the title is the anchor and the row opens the same
  # place (ADR-0064 rules 1 and 2); the badges narrow this page in place;
  # the session cell opens the producing turn.
  defp outputs_table(assigns) do
    ~H"""
    <%!-- sort: none — a group keeps the list's newest-first order; the list sorts. --%>
    <table id={@id} class="table table-sm">
      <thead>
        <tr>
          <th :for={label <- columns(@content?)} scope="col">{label}</th>
        </tr>
      </thead>
      <tbody>
        <tr :for={row <- @rows} id={"output-#{row.id}"} class="hover cursor-pointer">
          <td class="whitespace-nowrap">
            <.output_kind row={row} filter={@filter} via={@via} />
          </td>
          <td class="max-w-md">
            <.output_title row={row} gate={@gate} named?={@named?} />
            <span class="flex items-center gap-1.5">
              <.link
                :if={Drill.to({:output, row.id}, @ctx)}
                data-row-link
                id={"output-#{row.id}-locator"}
                navigate={Drill.to({:output, row.id}, @ctx)}
                title={row.locator}
                class="link link-hover block truncate font-mono text-xs"
              >
                <.output_locator row={row} />
              </.link>
              <span
                :if={is_nil(Drill.to({:output, row.id}, @ctx))}
                id={"output-#{row.id}-locator"}
                title={row.locator}
                class="block truncate font-mono text-xs"
              >
                <.output_locator row={row} />
              </span>
              <.output_external row={row} />
            </span>
          </td>
          <td :if={@content?} class="max-w-xs">
            <.output_repository row={row} filter={@filter} via={@via} />
          </td>
          <td class="text-xs">{roles_text(row)}</td>
          <td>
            <.output_confidence row={row} filter={@filter} via={@via} />
          </td>
          <td>
            <.output_session row={row} ctx={@ctx} />
          </td>
          <td class="whitespace-nowrap">
            <.output_observed row={row} />
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  # The cells the list and the grouped sections share.

  defp output_kind(assigns) do
    ~H"""
    <.link
      id={"output-#{@row.id}-kind"}
      patch={refilter(@filter, :kind, @row.kind, @via)}
      title={"Only #{Terms.output_kind(@row.kind, 2)}"}
    >
      <.chip value={@row.kind}>{Terms.output_kind(@row.kind)}</.chip>
    </.link>
    """
  end

  # The title is prose: on a named person's rows it is under the gate.
  defp output_title(%{row: %{withheld?: true}} = assigns) do
    ~H"""
    <div id={"output-#{@row.id}-content-withheld"} class="text-xs italic text-base-content/60">
      content not disclosed
    </div>
    """
  end

  defp output_title(assigns) do
    assigns = assign(assigns, :shown, title(assigns.row, assigns.gate, assigns.named?))

    ~H"""
    <div :if={@shown} class="truncate font-medium" title={@shown}>{@shown}</div>
    <div :if={@row.title && is_nil(@shown)}>
      <PersonProse.mark id={"output-#{@row.id}-title-withheld"} what="title" />
    </div>
    """
  end

  # A withheld locator reads as the output's short id, never a blank.
  defp output_locator(%{row: %{withheld?: true}} = assigns) do
    ~H"""
    <span class="text-base-content/60">output {String.slice(@row.id, 0, 8)}</span>
    """
  end

  defp output_locator(assigns), do: ~H"{@row.locator}"

  defp output_external(assigns) do
    ~H"""
    <a
      :if={@row.href}
      id={"output-#{@row.id}-external"}
      href={@row.href}
      target="_blank"
      rel="noopener"
      title="Open outside ixway"
      class="shrink-0 text-base-content/50 hover:text-base-content"
    >
      <.icon name="hero-arrow-top-right-on-square" class="size-3" />
    </a>
    """
  end

  defp output_repository(assigns) do
    ~H"""
    <.link
      :if={@row.repository}
      id={"output-#{@row.id}-repository"}
      patch={refilter(@filter, :repository, @row.repository, @via)}
      class="link link-hover block truncate font-mono text-xs"
      title="Only this repository"
    >
      {@row.repository}
    </.link>
    <span :if={is_nil(@row.repository)} class="text-base-content/30">—</span>
    <div :if={@row.branch} class="truncate text-xs text-base-content/60" title={@row.branch}>
      {@row.branch}
    </div>
    """
  end

  defp output_confidence(assigns) do
    ~H"""
    <.confidence_badge
      id={"output-#{@row.id}-confidence"}
      confidence={@row.confidence}
      patch={refilter(@filter, :confidence, @row.confidence, @via)}
      title="Locator confidence: exact from the producer's own result, inferred from the input or a neighbouring line"
    />
    """
  end

  defp output_session(assigns) do
    ~H"""
    <.short_id
      id={"output-#{@row.id}-session"}
      value={@row.asserted_key || @row.session_id}
      length={12}
      href={session_href(@row, @ctx)}
    />
    """
  end

  defp output_observed(assigns) do
    ~H"""
    <span class="whitespace-nowrap font-mono text-xs text-base-content/60">
      <span :if={@row.observed_at} title={TimeText.format(@row.observed_at, :second)}>
        {TimeText.display(@row.observed_at, :short)}
      </span>
      <span :if={is_nil(@row.observed_at)}>—</span>
    </span>
    """
  end

  defp roles_text(%{roles: []}), do: "—"
  defp roles_text(%{roles: roles}), do: Enum.join(roles, ", ")

  defp observed_key(%{observed_at: nil}), do: nil
  defp observed_key(%{observed_at: at}), do: DateTime.to_unix(at, :microsecond)

  defp columns(true),
    do: ["Kind", "Output", "Repository", "Roles", "Confidence", "Session", Terms.measure(:time)]

  defp columns(false),
    do: ["Kind", "Output", "Roles", "Confidence", "Session", Terms.measure(:time)]

  defp scope_line(filter, coverage, filter_opts, read_at),
    do:
      ScopeLine.read(filter, {coverage.outputs, "output"}, read_at,
        filtered: Filters.filtered?(filter, filter_opts)
      )

  defp grouping_options(content?) do
    for grouping <- groupings(content?),
        do: {grouping, Keyword.fetch!(grouping_labels(), grouping)}
  end

  defp grouping_labels,
    do: [list: "List", repository: "By repository"]

  defp panel_ctx(filter, panels),
    do: %{window: filter.time_range, via: :outputs, admitted: panels.admitted}

  defp session_href(%{turn_id: nil} = row, ctx), do: Drill.to({:session, row.session_id}, ctx)
  defp session_href(row, ctx), do: Drill.to({:session, row.session_id, turn: row.turn_id}, ctx)

  # A title is prose: on a named person's rows it is under the gate.
  defp title(row, gate, true), do: Gate.prose(gate, row.title)
  defp title(row, _gate, false), do: row.title

  defp plural(1, noun), do: noun
  defp plural(_count, "repository"), do: "repositories"
  defp plural(_count, noun), do: noun <> "s"

  defp refusal_text(:individual_level_off), do: "Person rows are off (insights.individual_level)"

  defp refusal_text({:floor, floor}),
    do: "A person is a group of one, under the floor of #{floor} (insights.min_group_size)"

  # A badge narrows to its own value, replacing whatever the field held.
  defp refilter(filter, field, value, via) do
    Filters.link(
      ~p"/outputs",
      filter |> Filter.drop(field) |> Filter.put({field, :eq, value}),
      Keyword.put(@filter_opts, :via, via)
    )
  end

  # Outward: the sessions these outputs came from, carrying what `/sessions`
  # can parse of this filter — key, unit, person, and the window.
  defp sessions_href(filter, window) do
    carried =
      filter
      |> Filter.clauses()
      |> Enum.filter(fn {field, _op, _value} -> field in [:key, :org_unit, :principal] end)
      |> Enum.reduce(Filter.new(:sessions), &Filter.put(&2, &1))

    Drill.to({:sessions, carried}, %{window: window, via: :outputs})
  end

  defp workforce_href(filter) do
    case Org.scope_of(filter) do
      {:principal, id} -> Drill.to({:principal, id}, %{via: :outputs})
      {:unit, id} -> Drill.to({:org_unit, id}, %{via: :outputs})
      _org_or_unattributed -> nil
    end
  end

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
