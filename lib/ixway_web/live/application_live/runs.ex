defmodule IxwayWeb.ApplicationLive.Runs do
  @moduledoc """
  A filterable run explorer for one project-scoped application.

  The page's scope is its URL (ADR-0064 P3-A), read by
  `IxwayWeb.Filters` over the `:runs` vocabulary: environment, release,
  workflow version, experiment, cohort, path, node, outcome, and a window
  on when the run started. The comparison tables and the path cards
  partition by those same dimensions, so a row of either is a same-page
  re-filter (`patch`) rather than a dead cell (ADR-0064 §2.4). `project`
  is the page's own param and rides along untouched.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  alias Ixway.Execution
  alias Ixway.Execution.{App, Queries}
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias IxwayWeb.{AccessPolicy, Drill, Filters, Metric, ScopeLine, Terms}
  alias Plug.Conn.Query

  # This page's allowlist, and how its URL is read. See `IxwayWeb.Filters`.
  @dims [
          :window,
          :environment,
          :release,
          :workflow_version,
          :experiment,
          :cohort,
          :path,
          :node,
          :outcome
        ] ++ [:work_repository]
  # No default window: the run list has always been the newest hundred,
  # whenever they ran. `app_id` is the route's, `project` the page's. The
  # picker offers the lists' presets (`Filters.list_presets/0`): this is an
  # entity list, like Requests and Sessions.
  @filter_opts [entity: :runs, page_params: ["project", "app_id"]]

  @doc """
  The page's allowlist and codec options, for Ask's page context
  (`IxwayWeb.AskContext`), which reads this page's URL the way the page does.
  """
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  # With a window the line is the shared read form; without one the
  # population says what the list is: the newest runs, whenever they ran.
  defp scope_line(%Filter{time_range: %{window: window}} = filter, runs, read_at)
       when not is_nil(window),
       do: ScopeLine.read(filter, {length(runs), "run"}, read_at)

  defp scope_line(filter, runs, read_at),
    do: ScopeLine.read(filter, "newest #{Metric.delimit(length(runs))} runs", read_at)

  defp cost_key(%{cost_usd: %Decimal{} = cost}), do: Decimal.to_float(cost)
  defp cost_key(%{cost_usd: cost}), do: cost

  defp run_elapsed(%{ended_at: nil}), do: nil
  defp run_elapsed(trace), do: DateTime.diff(trace.ended_at, trace.started_at, :microsecond)

  @impl true
  def mount(%{"app_id" => app_id} = params, _session, socket) do
    project = Execution.project_scope(params["project"])
    scope = socket.assigns.current_scope

    # Missing and refused leave by the same road with the same flash.
    with %App{} = app <- fetch_app(app_id, project.id),
         {:ok, %{content?: content?}} <- AccessPolicy.admit_detail(scope, {:application, app.id}) do
      {:ok,
       socket
       |> assign(:custody, {:application, app.id})
       |> assign(:page_title, "#{app.name} runs")
       |> assign(:project, project)
       |> assign(:app, app)
       |> assign_dims(content?)
       |> assign(:filter_opts, @filter_opts)
       |> assign(:presets, Filters.list_presets())}
    else
      _ ->
        {path, message} =
          AccessPolicy.detail_refusal(
            __MODULE__,
            scope,
            {~p"/applications?project=#{project.id}", "No such application."}
          )

        {:ok, socket |> put_flash(:error, message) |> push_navigate(to: path)}
    end
  end

  @impl true
  def handle_params(params, _uri, %{assigns: %{app: app, project: project}} = socket) do
    socket = refresh_dims(socket)
    filter = Filters.parse(params, socket.assigns.dims, @filter_opts)
    scope = [filter: filter]

    {:noreply,
     socket
     |> assign(:filter, filter)
     |> assign(
       :via,
       Drill.origin(Filters.via(params), :applications, socket.assigns.current_scope)
     )
     |> assign(:intelligence, Queries.workflow_intelligence(project.id, app.id, scope))
     |> assign(:runs, Queries.runs(project.id, app.id, scope))
     |> assign(:read_at, DateTime.utc_now())}
  end

  # A redirected mount (no such application) has no app to read for.
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # The repository is work context: a reader without content access is neither
  # offered it nor filtered by it (`Filters.reader_dims/3`). The people
  # dimensions are not on this page. Re-read on every address, so a withdrawn
  # grant closes it at the next patch.
  defp refresh_dims(%{assigns: %{app: app, current_scope: scope}} = socket) do
    case AccessPolicy.admit_detail(scope, {:application, app.id}) do
      {:ok, %{content?: content?}} -> assign_dims(socket, content?)
      :error -> assign_dims(socket, false)
    end
  end

  defp assign_dims(socket, custody_content?) do
    {_people?, org_content?} = AccessPolicy.dimension_disclosure(socket.assigns.current_scope)
    content? = custody_content? or org_content?

    if socket.assigns[:content?] == content? and Map.has_key?(socket.assigns, :options) do
      socket
    else
      dims = Filters.reader_dims(@dims, true, content?)

      socket
      |> assign(:content?, content?)
      |> assign(:dims, dims)
      |> assign(:options, Filters.options_for(dims, :runs))
    end
  end

  # The id comes from the URL, so it is cast before it reaches the query: an
  # uncast binary that is not a UUID raises `Ecto.Query.CastError` (a 500)
  # instead of reaching the "No such application" flash the mount intends.
  defp fetch_app(app_id, project_id) do
    case Ecto.UUID.cast(app_id) do
      {:ok, id} -> Repo.get_by(App, id: id, project_id: project_id)
      :error -> nil
    end
  end

  defp authorized_handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to: page_path(socket, Filters.to_params(params, socket.assigns.dims, @filter_opts))
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: clear(socket))}

  # This page's bare path: the application's runs under its project.
  # The page's own address keeps the reader's origin (ADR-0216).
  defp clear(%{assigns: %{app: app, project: project, via: via}}), do: clear(app, project, via)
  defp clear(app, project, via), do: Drill.to({:application, app.id, project.id}, %{via: via})

  defp page_path(socket, params) do
    base = clear(socket)
    separator = if String.contains?(base, "?"), do: "&", else: "?"
    base <> separator <> Query.encode(params)
  end

  # A same-page re-filter: the page narrowed to one value of a dimension
  # (the row's value replacing the page's clause on that field), spelled
  # by the codec so the target parses exactly what the row wrote. A row
  # with no value names nothing to narrow to.
  defp narrow_href(_path, _filter, _field, nil), do: nil

  defp narrow_href(path, filter, field, value) do
    filter = filter |> Filter.drop(field) |> Filter.put({field, :eq, value})
    Filters.link(path, filter, @filter_opts)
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
      active={:applications}
      via={@via}
      filter={@filter}
    >
      <.page_heading
        title={@app.name}
        scope={scope_line(@filter, @runs, @read_at)}
        ask={%{page: "Application runs", application: @app.name}}
        current_scope={@current_scope}
      >
        <:info label="About application runs">
          Execution runs. Cost is summed only from correlated gateway ledger rows.
        </:info>
        <:aside>
          <.link navigate={~p"/applications?project=#{@project.id}"} class="btn btn-ghost btn-sm">
            All applications
          </.link>
        </:aside>
      </.page_heading>

      <.filter_bar
        primary={[:environment, :release, :outcome]}
        id="run-filters"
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
        clear={clear(@app, @project, @via)}
        options={@options}
      />

      <.comparison_panel
        id="release-comparison"
        title="Release outcome comparison"
        dimension="Release"
        field={:release}
        rows={@intelligence.comparisons.release}
        href={&narrow_href(clear(@app, @project, @via), @filter, :release, &1)}
      />

      <div class="grid gap-4 xl:grid-cols-3" id="workflow-comparisons">
        <.comparison_panel
          id="workflow-version-comparison"
          title="Workflow versions"
          dimension="Version"
          field={:workflow_version}
          rows={@intelligence.comparisons.workflow_version}
          href={&narrow_href(clear(@app, @project, @via), @filter, :workflow_version, &1)}
        />
        <.comparison_panel
          id="experiment-comparison"
          title="Experiments"
          dimension="Experiment"
          field={:experiment}
          rows={@intelligence.comparisons.experiment}
          href={&narrow_href(clear(@app, @project, @via), @filter, :experiment, &1)}
        />
        <.comparison_panel
          id="cohort-comparison"
          title="Cohorts"
          dimension="Cohort"
          field={:cohort}
          rows={@intelligence.comparisons.cohort}
          href={&narrow_href(clear(@app, @project, @via), @filter, :cohort, &1)}
        />
      </div>

      <.panel
        title="Observed workflow paths"
        subtitle="Grouped by topology"
      >
        <:info label="About workflow paths">
          Stable normalized topology is grouped separately from versioned revisions.
        </:info>
        <div id="workflow-map" class="grid gap-4 p-4 xl:grid-cols-2">
          <article
            :for={path <- @intelligence.paths}
            id={"workflow-path-#{fingerprint(path.path_fingerprint)}"}
            class="rounded-box border border-base-300 p-4"
          >
            <%!-- A path is a filter on this page: its runs are the list below, narrowed. --%>
            <div class="flex flex-wrap items-start justify-between gap-2">
              <div>
                <h3 class="font-semibold">{path.workflow_name || "unnamed workflow"}</h3>
                <p class="font-mono text-xs text-base-content/60">
                  <.link
                    id={"workflow-path-#{fingerprint(path.path_fingerprint)}-runs"}
                    patch={
                      narrow_href(
                        clear(@app, @project, @via),
                        @filter,
                        :path,
                        hex(path.path_fingerprint)
                      )
                    }
                    class="link link-hover"
                  >
                    path {fingerprint(path.path_fingerprint)}
                  </.link>
                  · {Metric.delimit(path.revisions)} revision(s)
                </p>
              </div>
              <span class="badge badge-outline">{Metric.delimit(path.runs)} runs</span>
            </div>
            <div class="mt-3 flex flex-wrap items-center gap-2">
              <span
                :for={node <- path.nodes}
                class={["badge badge-lg", node_tone(node)]}
                title={"#{Metric.delimit(node.calls)} calls · #{Metric.delimit(node.errors)} errors · #{display_duration(node.duration_us)} observed"}
              >
                {node.kind}: {node.name}
              </span>
            </div>
            <ul class="mt-3 space-y-1 text-xs text-base-content/60">
              <li :for={edge <- path.edges}>
                {edge.from_name} → {edge.to_name} · {edge.relation} · {Metric.delimit(edge.calls)} calls
              </li>
            </ul>
            <p class="mt-3 text-xs text-base-content/60">
              Elapsed p50 {display_duration(path.elapsed_p50_us)} · Causal path p50 {display_duration(
                path.critical_p50_us
              )} ·
              <.money
                amount={path.cost.cost_usd}
                unpriced_count={path.cost.unpriced_requests}
              />
            </p>
          </article>
          <p :if={@intelligence.paths == []} class="text-sm text-base-content/60">
            No matching workflow paths.
          </p>
        </div>
      </.panel>

      <div class="grid gap-4 xl:grid-cols-2">
        <.panel
          title="Workflow path facts"
          subtitle="Observed facts only"
        >
          <%!--
            A direct finding names the run it was observed in and opens it;
            an efficiency finding is a fact about a workflow path across
            runs, and lands nowhere until the runs list filters by path.
          --%>
          <ul id="workflow-findings" class="divide-y divide-base-300">
            <li
              :for={{finding, index} <- Enum.with_index(@intelligence.findings)}
              id={"finding-#{index}"}
              class="p-4 text-sm"
            >
              <span class="flex items-start justify-between gap-3">
                <span>
                  <.link
                    :if={finding_href(finding, @app.id, @project.id, @via)}
                    navigate={finding_href(finding, @app.id, @project.id, @via)}
                    class="link link-hover font-semibold"
                  >
                    {finding_label(finding)}
                  </.link>
                  <strong :if={!finding_href(finding, @app.id, @project.id, @via)}>
                    {finding_label(finding)}
                  </strong>
                  <p class="mt-1 text-xs text-base-content/60">{finding_evidence(finding)}</p>
                </span>
                <.drill
                  id={"finding-#{index}-drill"}
                  href={finding_href(finding, @app.id, @project.id, @via)}
                  kind={:detail}
                  label="Open run"
                />
              </span>
            </li>
          </ul>
          <p :if={@intelligence.findings == []} class="p-4 text-sm text-base-content/60">
            No tool, retrieval, retry, branch, or agent-node findings in this window.
          </p>
        </.panel>

        <.panel
          title="Repeat-call candidates"
          subtitle="Recurring model or agent nodes"
        >
          <:info label="About repeat-call candidates">
            Replacement costs remain unknown until measured.
          </:info>
          <ul id="application-debt-candidates" class="divide-y divide-base-300">
            <li :for={candidate <- @intelligence.debt_candidates} class="p-4 text-sm">
              <div class="flex justify-between gap-3">
                <strong>{candidate.kind}: {candidate.name}</strong>
                <span class="badge badge-ghost badge-sm">candidate</span>
              </div>
              <p class="mt-1 text-xs text-base-content/60">
                {Metric.delimit(candidate.occurrences)} calls across {Metric.delimit(candidate.runs)} runs · exact correlated cost
                <.money
                  amount={candidate.cost.cost_usd}
                  unpriced_count={candidate.cost.unpriced_requests}
                /> · replacement build/runtime cost unknown
              </p>
            </li>
          </ul>
          <p :if={@intelligence.debt_candidates == []} class="p-4 text-sm text-base-content/60">
            No candidate crosses the recurring-evidence threshold.
          </p>
        </.panel>
      </div>

      <.empty_state
        :if={@runs == []}
        reason={empty_reason(@filter)}
        title={empty_title(@filter, "runs")}
      >
        Exported traces appear here after the ingest lane settles.
      </.empty_state>

      <.live_component
        :if={@runs != []}
        module={IxwayWeb.DataTable}
        id="application-runs"
        rows={@runs}
        row_id={&trace_hex(&1.trace.trace_id)}
        row_drill={&run_href(&1.trace, @app.id, @project.id, @via)}
      >
        <:col
          :let={row}
          label="Run"
          sort={&trace_hex(&1.trace.trace_id)}
          field={:run}
          class="font-mono text-xs"
        >
          {trace_short(row.trace.trace_id)}
        </:col>
        <:col
          :let={row}
          label="Workflow"
          sort={&(&1.trace.workflow_name || &1.trace.name)}
          field={:workflow}
        >
          {row.trace.workflow_name || row.trace.name || "—"}
        </:col>
        <:col :let={row} label="Release" sort={& &1.trace.release} field={:release}>
          {row.trace.release || "—"}
        </:col>
        <:col :let={row} label="Spans" sort={& &1.trace.span_count} field={:spans} align="right">
          {Metric.delimit(row.trace.span_count)}
        </:col>
        <:col :let={row} label="Requests" sort={:requests} align="right">
          {Metric.delimit(row.requests)}
        </:col>
        <:col :let={row} label="Outcomes" sort={:outcomes} align="right">
          {Metric.delimit(row.outcomes)}
        </:col>
        <:col :let={row} label="Elapsed" sort={&run_elapsed(&1.trace)} field={:elapsed}>
          {run_duration(row.trace)}
        </:col>
        <:col
          :let={row}
          label={Terms.measure(:cost)}
          sort={&cost_key/1}
          field={:cost_usd}
          align="right"
        >
          <.money amount={row.cost_usd} unpriced_count={row.unpriced_requests} />
        </:col>
      </.live_component>
    </Layouts.app>
    """
  end

  defp trace_hex(nil), do: nil
  defp trace_hex(value), do: Base.encode16(value, case: :lower)

  defp run_href(%{trace_id: trace_id}, app_id, project_id, via),
    do: Drill.to({:run, app_id, trace_hex(trace_id), project_id}, %{via: via})

  defp finding_href(%{trace_id: trace_id}, app_id, project_id, via) when is_binary(trace_id),
    do: Drill.to({:run, app_id, trace_hex(trace_id), project_id}, %{via: via})

  defp finding_href(_efficiency_finding, _app_id, _project_id, _via), do: nil
  defp trace_short(value), do: value |> trace_hex() |> binary_part(0, 12)

  defp run_duration(%{ended_at: nil}), do: "open"

  defp run_duration(trace),
    do: display_duration(DateTime.diff(trace.ended_at, trace.started_at, :microsecond))

  defp display_duration(us), do: IxwayWeb.DurationText.from_us(us)
  defp rubric(%{rubric_name: nil}), do: "—"
  defp rubric(row), do: "#{row.rubric_name}@#{row.rubric_version}"
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :dimension, :string, required: true
  attr :field, :atom, required: true, doc: "the dimension a row's value is a filter on"
  attr :rows, :list, required: true
  attr :href, :any, required: true, doc: "value -> the page narrowed to it, or nil"

  # A row's value is a same-page re-filter: the tables partition by the
  # dimensions the URL reads, so the cell that names a value is the link
  # that narrows the page to it (ADR-0064 §2.4). The unassigned row names
  # nothing and stays inert.
  defp comparison_panel(assigns) do
    ~H"""
    <.panel
      title={@title}
      subtitle="By outcome rubric"
    >
      <:info label="About the comparison">
        Rubric, denominator, coverage, latency and complete-cost semantics stay visible on every
        row.
      </:info>
      <%!-- sort: none — one row per partition value, in the order the comparison reads them --%>
      <.live_component
        module={IxwayWeb.DataTable}
        id={@id}
        rows={@rows}
        row_id={&"#{dom_id(&1.value)}-#{dom_id(&1.name)}"}
        row_drill={&@href.(&1.value)}
        row_patch
      >
        <:col :let={row} label={@dimension}>
          <span :if={@href.(row.value)}>{row.value}</span>
          <span :if={!@href.(row.value)}>unassigned</span>
        </:col>
        <:col :let={row} label="Runs" align="right">{Metric.delimit(row.runs)}</:col>
        <:col :let={row} label="Outcome">
          {row.name || "No outcome"}<br /><span class="text-xs text-base-content/60">{rubric(row)}</span>
        </:col>
        <:col :let={row} label="Coverage">
          {Metric.delimit(row.reported_runs)}/{Metric.delimit(row.denominator)} · {percent(
            row.coverage
          )}
        </:col>
        <:col :let={row} label="Success" align="right">
          {Metric.delimit(row.successful_runs)}/{Metric.delimit(row.eligible_runs)}
        </:col>
        <:col :let={row} label="Elapsed p50 / Causal path p50">
          {display_duration(row.elapsed_p50_us)} / {display_duration(row.critical_p50_us)}
        </:col>
        <:col :let={row} label="Cost / success">
          <.money
            amount={row.cost_per_successful_outcome}
            unpriced_count={row.cost.unpriced_requests}
          />
        </:col>
      </.live_component>
    </.panel>
    """
  end

  defp fingerprint(value), do: value |> hex() |> binary_part(0, 12)
  defp hex(value), do: Base.encode16(value, case: :lower)

  defp node_tone(%{errors: errors}) when errors > 0, do: "badge-error"
  defp node_tone(_node), do: "badge-ghost"

  defp finding_label(%{kind: kind, node: node}), do: "#{humanize(kind)} · #{node}"
  defp finding_label(%{kind: kind, name: name}), do: "#{humanize(kind)} · #{name}"
  defp finding_label(%{kind: kind}), do: humanize(kind)

  defp finding_evidence(%{evidence: evidence}) do
    evidence
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map_join(" · ", fn {key, value} -> "#{humanize(key)} #{format_evidence(value)}" end)
  end

  defp finding_evidence(_finding), do: "See the matching run for evidence."

  defp format_evidence(value) when is_float(value), do: Float.round(value, 3)
  defp format_evidence(value), do: value
  defp humanize(value), do: value |> to_string() |> String.replace("_", " ")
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
