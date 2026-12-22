defmodule IxwayWeb.WorkloadLive do
  @moduledoc """
  Organization workload: authorized project backlog and retained delivery
  outcomes.

  The backlog columns are current state. The outcome columns count status
  changes inside the window in the URL (`IxwayWeb.Filters`, seven days by
  default). Submissions are retained for `Ixway.Batches.Workload.retention_days/0`
  days, so the picker offers only the Organization presets that fit inside
  that, and a link naming a longer preset (30d, All) reads the default
  instead of silently returning less.
  """
  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  alias Ixway.Batches.Workload
  alias Ixway.Query.Filter
  alias IxwayWeb.{AccessPolicy, AsyncRead, Charts, Drill, Filters, Metric, QueueComponents}
  alias IxwayWeb.ScopeLine

  @dims [:window]
  @filter_opts [entity: :requests, default_window: :week]

  @doc "The page's allowlist and codec options, for the tab strip and Ask."
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  @impl true
  def mount(_params, _session, socket),
    do:
      {:ok,
       socket
       |> assign(
         page_title: "Workload",
         projects: [],
         project: nil,
         at: nil,
         unit_limited: false,
         filter_opts: @filter_opts,
         presets: Enum.filter(Filters.org_presets(), &retained?(window(&1), DateTime.utc_now()))
       )
       |> AsyncRead.init()}

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply,
     socket
     |> assign(project: params["project"], filter: parse(params, DateTime.utc_now()))
     |> read()}
  end

  @impl true
  def handle_event("filter", params, socket) do
    query =
      params |> Filters.to_params(@dims, @filter_opts) |> put_project(socket.assigns.project)

    {:noreply, push_patch(socket, to: ~p"/workload?#{query}")}
  end

  def handle_event("clear", _params, socket), do: {:noreply, push_patch(socket, to: path(socket))}
  def handle_event("refresh", _, socket), do: {:noreply, read(socket)}

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  defp read(socket) do
    scope = socket.assigns.current_scope
    filter = socket.assigns.filter

    AsyncRead.start(socket, fn ->
      now = DateTime.utc_now()
      # A typed range with only an end reads from the start of what is retained.
      {since, until} = Filter.time_bounds(filter, now)
      since = since || DateTime.add(now, -Workload.retention_days(), :day)
      Workload.snapshot(scope, now, {since, until})
    end)
  end

  # The window in the URL, or the default when the link named none, named
  # one the codec cannot read, or named a preset reaching past what is
  # retained. A range the reader typed is kept: its bounds say what it covers.
  defp parse(params, now) do
    case Filters.parse(params, @dims, @filter_opts) do
      %Filter{time_range: %{window: nil}} = range ->
        range

      filter ->
        if retained?(filter, now), do: filter, else: Filters.parse(%{}, @dims, @filter_opts)
    end
  end

  defp retained?(filter, now) do
    case Filter.time_bounds(filter, now) do
      {nil, _to} ->
        false

      {from, _to} ->
        DateTime.compare(from, DateTime.add(now, -Workload.retention_days(), :day)) != :lt
    end
  end

  defp window(window),
    do: %{Filter.new(:requests) | time_range: %{window: window, from: nil, to: nil}}

  # The page's own address with only the project kept: what Clear returns to.
  defp path(%{assigns: %{project: nil}}), do: ~p"/workload"
  defp path(%{assigns: %{project: project}}), do: ~p"/workload?project=#{project}"

  # A link that keeps the window the reader chose.
  defp link_to(filter, project),
    do: ~p"/workload?#{filter |> Filters.encode(@filter_opts) |> put_project(project)}"

  defp put_project(query, nil), do: query
  defp put_project(query, project), do: Map.put(query, "project", project)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:workload}
    >
      <div class="space-y-5">
        <div class="flex flex-wrap justify-between gap-3">
          <.page_heading
            title="Workload"
            scope={ScopeLine.read(@filter, scope_population(@at, @projects), @at)}
            ask={%{page: "Workload", window: Filters.window_short(@filter)}}
            current_scope={@current_scope}
            views={@saved_views}
          >
            <:info label="About workload progress">
              Backlog includes current durable work. Outcomes count request status changes in the selected window; submissions are retained for seven days.
              Unsuccessful includes failed, interrupted, expired and unauthorized requests.
              Attempt expiry bounds dispatch; completion time and business efficacy require separate evidence.
            </:info>
          </.page_heading>
          <AsyncRead.status id="workload" loading={@loading?} label="project workload" />
        </div>
        <Layouts.page_tabs active={:workload} filter={@filter} current_scope={@current_scope} />
        <.filter_bar
          id="workload-filters"
          dims={[:window]}
          filter={@filter}
          opts={@filter_opts}
          presets={@presets}
        />
        <div class="flex flex-wrap gap-3 text-sm">
          <.link :if={@project} patch={link_to(@filter, nil)} class="link">
            All authorized projects →
          </.link>
          <.link
            :if={AccessPolicy.allowed?(IxwayWeb.SpendLive, @current_scope)}
            navigate={~p"/spend"}
            class="link"
          >Observed spend →</.link>
          <.link
            :if={AccessPolicy.allowed?(IxwayWeb.SavingsLive, @current_scope)}
            navigate={~p"/savings"}
            class="link"
          >Savings evidence →</.link>
        </div>
        <AsyncRead.failed id="workload-failed" failed={@failed} label="project workload" />
        <div :if={!@read_at && !@failed} id="workload-skeleton" role="status" class="space-y-3">
          <span class="sr-only">Loading workload…</span><span class="ix-skel is-label"></span><span class="ix-skel"></span><span class="ix-skel"></span>
        </div>
        <p :if={@read_at && @unit_limited} id="workload-unit-limited" class="text-sm text-muted">
          Unit-scoped workload is unavailable: these submissions carry project custody without trusted unit attribution.
        </p>
        <.project_tables
          :if={@read_at}
          rows={selected_projects(@projects, @project)}
          at={@at}
          window={Filters.window_short(@filter)}
        />
      </div>
    </Layouts.app>
    """
  end

  defp scope_population(nil, _projects), do: nil
  defp scope_population(_at, projects), do: {length(projects), "authorized project"}

  defp selected_projects(projects, nil), do: projects
  defp selected_projects(projects, id), do: Enum.filter(projects, &(&1.id == id))

  defp project_tables(assigns) do
    ~H"""
    <.empty_state :if={@rows == []} reason={:none} title="No projects in this scope">
      <.link navigate={~p"/me/jobs"} class="link">Your jobs →</.link>
    </.empty_state>
    <.panel
      :if={@rows != []}
      viz="workload-outcomes-viz"
      id="workload-progress"
      title="Delivery outcomes"
      subtitle={"Retained requests · #{@window}"}
    >
      <.viz panel_toggle id="workload-outcomes-viz" title="Request outcomes">
        <:chart>
          <Charts.bar
            id="workload-outcomes"
            rows={status(@rows)}
            unit={:count}
            label={"Completed, unsuccessful and cancelled requests · #{@window}"}
          />
        </:chart>
        <:table>
          <.live_component
            module={IxwayWeb.DataTable}
            id="workload-outcome-table"
            rows={status(@rows)}
            row_id={& &1.label}
            row_drill={& &1.drill}
            sort={{:value, :desc}}
          >
            <:col :let={row} label="Outcome" sort={:label}>{row.label}</:col>
            <:col :let={row} label="Requests" sort={:value}>{Metric.delimit(row.value)}</:col>
          </.live_component>
        </:table>
      </.viz>
    </.panel>
    <.panel
      :if={@rows != []}
      id="workload-projects"
      title="Project workload"
      subtitle={"Current backlog · outcomes #{@window}"}
    >
      <:info label="About project disclosure">
        Project totals require aggregate authority. Inspecting named jobs also requires project metadata disclosure.
        Workflow changes require current project administration and recent authentication.
      </:info>
      <.live_component
        module={IxwayWeb.DataTable}
        id="workload-project-table"
        rows={@rows}
        row_id={& &1.id}
        row_drill={&Drill.to({:workload_project, &1.id}, %{via: :workload})}
        sort={{:pending, :desc}}
      >
        <:col :let={row} label="Project" sort={:name}>{row.name}</:col>
        <:col :let={row} label="Pending" sort={:pending}>{Metric.delimit(row.pending)}</:col>
        <:col :let={row} label="Running" sort={:running}>{Metric.delimit(row.running)}</:col>
        <:col :let={row} label="Oldest pending" sort={:oldest}>
          {QueueComponents.age(row.oldest, @at)}
        </:col>
        <:col :let={row} label="Expiring in 5m" sort={:expiring}>{Metric.delimit(row.expiring)}</:col>
        <:col :let={row} label="Expired attempts" sort={:overdue}>{Metric.delimit(row.overdue)}</:col>
        <:col :let={row} label={"Completed · #{@window}"} sort={:completed}>
          {Metric.delimit(row.completed)}
        </:col>
        <:col :let={row} label={"Unsuccessful · #{@window}"} sort={:failed}>
          {Metric.delimit(row.failed)}
        </:col>
        <:col :let={row} label={"Cancelled · #{@window}"} sort={:cancelled}>
          {Metric.delimit(row.cancelled)}
        </:col>
        <:col :let={row} label="Jobs" sort={:metadata}>
          <.link
            :if={row.metadata}
            navigate={~p"/workload/jobs?project=#{row.id}"}
            class="link whitespace-nowrap"
          >Inspect jobs →</.link>
          <span :if={!row.metadata} class="text-xs text-muted">Aggregate access</span>
        </:col>
      </.live_component>
    </.panel>
    """
  end

  defp status(projects) do
    for {key, label} <- [
          completed: "Completed",
          failed: "Unsuccessful",
          cancelled: "Cancelled"
        ] do
      %{
        label: label,
        value: Enum.sum(Enum.map(projects, &Map.fetch!(&1, key))),
        drill: "#workload-projects"
      }
    end
  end
end
