defmodule IxwayWeb.ApplicationLive.Show do
  @moduledoc "One execution DAG/waterfall with ledger-authoritative request joins and annotations."

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents, only: [scope_banner: 1]

  alias Ixway.Execution
  alias Ixway.Execution.{App, Queries}
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias IxwayWeb.{AccessPolicy, Drill, Filters}

  @impl true
  def mount(%{"app_id" => app_id, "trace_id" => trace_id} = params, _session, socket) do
    project = Execution.project_scope(params["project"])
    scope = socket.assigns.current_scope

    # An application the reader may not open is the same answer as one that
    # does not exist.
    with {:app, %App{} = app} <- {:app, admitted_app(scope, app_id, project.id)},
         {:run, {:ok, run}} <- {:run, Queries.run(project.id, app.id, trace_id)} do
      {:ok,
       socket
       |> assign(:custody, {:application, app.id})
       |> assign(:page_title, "Run #{String.slice(trace_id, 0, 12)}")
       |> assign(:project, project)
       |> assign(:app, app)
       |> assign(:run, run)}
    else
      {:app, nil} -> {:ok, missing(socket, project, "No such application.")}
      {:run, _missing} -> {:ok, missing(socket, project, "No such run.")}
    end
  end

  defp admitted_app(scope, app_id, project_id) do
    with %App{} = app <- fetch_app(app_id, project_id),
         {:ok, _} <- AccessPolicy.admit_detail(scope, {:application, app.id}) do
      app
    else
      _ -> nil
    end
  end

  defp missing(socket, project, message) do
    {path, message} =
      AccessPolicy.detail_refusal(
        __MODULE__,
        socket.assigns.current_scope,
        {~p"/applications?project=#{project.id}", message}
      )

    socket
    |> put_flash(:error, message)
    |> push_navigate(to: path)
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     assign(
       socket,
       :via,
       Drill.origin(Filters.via(params), :applications, socket.assigns.current_scope)
     )}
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
    >
      <%!--
        The way back is the origin the reader drilled from, not a fixed
        button; the application's own runs stay one click away through its
        name in the subtitle, which keeps the project scope the banner's
        nav link cannot carry.
      --%>
      <.scope_banner
        filter={Filter.new(:requests)}
        opts={[entity: :requests]}
        via={@via}
        clear={Drill.to({:run, @app.id, trace_hex(@run.trace.trace_id), @project.id}, %{via: @via})}
      />

      <.page_heading
        title={@run.trace.name || "Application run"}
        scope={"#{@app.name} · #{String.slice(trace_hex(@run.trace.trace_id), 0, 12)}"}
        ask={%{page: "Application run", application: @app.name}}
        current_scope={@current_scope}
      >
        <:info label="About this run">
          One execution run of {@app.name}. Provider usage, route, timing and cost remain
          gateway-ledger truth.
        </:info>
        <:aside>
          <.link
            id="run-application"
            navigate={Drill.to({:application, @app.id, @project.id}, %{via: @via})}
            class="btn btn-ghost btn-xs"
          >
            {@app.name}
          </.link>
        </:aside>
      </.page_heading>

      <div class="ix-stats" id="run-figures">
        <%!-- drill: none — one run's own figures; this page is the entity --%>
        <.stat label="End to end" tone={:hero} hint="trace bounds">
          {IxwayWeb.DurationText.from_us(@run.elapsed_us)}
        </.stat>
        <.stat label="Causal path">
          <:info label="About the causal path">
            Exclusive work on the longest parent/link chain.
          </:info>
          {IxwayWeb.DurationText.from_us(@run.workflow.critical_active_us)}
        </.stat>
        <.stat label="Spans" hint={"#{delimit(orphan_count(@run.spans))} orphaned"}>
          <.metric_number value={length(@run.spans)} />
        </.stat>
        <.stat label="Gateway calls" hint="exact joins">
          <.metric_number value={length(@run.correlations)} />
        </.stat>
      </div>

      <.panel
        title="Execution waterfall"
        subtitle="Wall-clock, never summed"
      >
        <:info label="About the waterfall">
          Nested durations are never summed; parallel work shares wall-clock space.
        </:info>
        <div id="execution-waterfall" class="space-y-2 p-4">
          <div
            :for={span <- @run.spans}
            id={"span-#{span_hex(span.span_id)}"}
            class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 text-sm sm:grid-cols-[minmax(0,18rem)_minmax(3rem,1fr)_6rem]"
          >
            <div class="min-w-0" style={"padding-left: #{span_depth(span, @run.spans) * 0.75}rem"}>
              <p class="truncate font-medium" title={span.name}>{span.name}</p>
              <p class="truncate text-xs text-base-content/60">
                {span.kind} · {span.adapter}/{span.source} · {parent_label(span, @run.spans)}
              </p>
              <p :if={span_details(span) != []} class="truncate text-xs text-base-content/60">
                {Enum.join(span_details(span), " · ")}
              </p>
              <p
                :if={first_delta_label(span, @run.events)}
                class="truncate text-xs text-base-content/60"
              >
                {first_delta_label(span, @run.events)}
              </p>
              <%!--
                A model span correlated to a gateway request opens that
                request — the ledger row is the only place its usage, route
                and cost are truth. Spans without one have no page.
              --%>
              <.link
                :if={span_request_id(span, @run.correlations)}
                id={"span-#{span_hex(span.span_id)}-request"}
                navigate={
                  Drill.to({:request, span_request_id(span, @run.correlations)}, %{via: @via})
                }
                class="link link-hover text-xs"
              >
                gateway request {String.slice(span_request_id(span, @run.correlations), 0, 8)}
              </.link>
            </div>
            <div class="relative col-span-2 row-start-2 h-3 rounded bg-base-200 sm:col-span-1 sm:row-start-auto sm:h-6">
              <div
                class={bar_class(span, @run.workflow.critical_span_ids)}
                style={bar_style(span, @run.trace)}
                title={span.name}
              >
              </div>
            </div>
            <div class="text-right tabular-nums">{display_duration(span_duration(span))}</div>
          </div>
        </div>
      </.panel>

      <div id="run-detail-panels" class="@container min-w-0">
        <div class="grid items-start gap-4 @min-[72rem]:grid-cols-[minmax(28rem,2fr)_minmax(43rem,3fr)]">
          <.panel
            title="Time decomposition"
            subtitle="Interval unions"
            class="min-w-0"
          >
            <:info label="About the decomposition">
              Interval unions prevent nested and parallel stages from being added twice.
            </:info>
            <div id="run-time-decomposition" class="px-4 py-2">
              <.live_component
                module={IxwayWeb.DataTable}
                id="run-decomposition-table"
                page_size={5}
                row_height={40}
                rows={decomposition_rows(@run.workflow.decomposition)}
                row_id={& &1.stage}
                sort={{:us, :desc}}
              >
                <:col :let={row} label="Stage" sort={:stage}>{row.stage}</:col>
                <:col
                  :let={row}
                  label="Time"
                  sort={:us}
                  align="right"
                  class="tabular-nums"
                >
                  {display_duration(row.us)}
                </:col>
              </.live_component>
            </div>
          </.panel>

          <.panel
            title="Correlated model traffic"
            subtitle="Gateway ledger truth"
            class="min-w-0"
          >
            <div class="overflow-x-auto">
              <.live_component
                :if={@run.correlations != []}
                module={IxwayWeb.DataTable}
                id="run-gateway-requests"
                page_size={5}
                row_height={40}
                rows={@run.correlations}
                row_id={& &1.request.id}
                row_drill={&Drill.to({:request, &1.request.id}, %{via: @via})}
              >
                <:col
                  :let={entry}
                  label="Request"
                  field={:request}
                  sort={& &1.request.id}
                  width={136}
                  grow={false}
                  class="font-mono text-xs"
                >
                  {String.slice(entry.request.id, 0, 12)}
                </:col>
                <%!-- The span is on this page: a fragment, not a navigation. --%>
                <:col
                  :let={entry}
                  label="Correlated span"
                  field={:span}
                  sort={&correlated_span_label/1}
                  width={176}
                  grow
                >
                  <a
                    :if={entry.span}
                    href={"#span-#{span_hex(entry.span.span_id)}"}
                    class="link link-hover"
                  >
                    {correlated_span_label(entry)}
                  </a>
                  <span :if={is_nil(entry.span)}>{correlated_span_label(entry)}</span>
                </:col>
                <:col
                  :let={entry}
                  label="Session"
                  field={:session}
                  sort={& &1.request.derived_session_id}
                  hidden
                >
                  <.short_id
                    value={entry.request.derived_session_id}
                    href={Drill.to({:session, entry.request.derived_session_id}, %{via: @via})}
                  />
                </:col>
                <:col
                  :let={entry}
                  label="Method"
                  field={:method}
                  sort={& &1.correlation.method}
                  hidden
                >
                  <.chip value={entry.correlation.method} />
                </:col>
                <:col
                  :let={entry}
                  label="Model"
                  field={:model}
                  sort={&correlated_model/1}
                  width={156}
                  grow
                >
                  {correlated_model(entry)}
                </:col>
                <:col
                  :let={entry}
                  label="Backend"
                  field={:backend}
                  sort={& &1.request.backend_id}
                  hidden
                >
                  {entry.request.backend_id || "—"}
                </:col>
                <:col
                  :let={entry}
                  label="Status"
                  field={:status}
                  sort={& &1.request.status}
                  width={112}
                >
                  <.status_badge status={entry.request.status} />
                </:col>
                <:col
                  :let={entry}
                  label="Cost"
                  field={:cost}
                  sort={& &1.request.cost_usd}
                  width={102}
                  align="right"
                >
                  <.money amount={entry.request.cost_usd} unpriced={entry.request.unpriced} unit />
                </:col>
              </.live_component>
              <p :if={@run.correlations == []} class="p-4 text-sm text-base-content/60">
                No gateway requests correlated. SDK token or cost estimates are not substituted.
              </p>
            </div>
          </.panel>
        </div>
      </div>

      <div class="grid gap-4 xl:grid-cols-3">
        <.panel title="Named outcomes" subtitle="With rubric and eligibility">
          <ul class="divide-y divide-base-300">
            <li :for={outcome <- @run.outcomes} class="p-4 text-sm">
              <div class="flex justify-between gap-3">
                <strong>{outcome.name}</strong><span>{outcome_value(outcome)}</span>
              </div>
              <p class="mt-1 text-xs text-base-content/60">
                {outcome.rubric_name}@{outcome.rubric_version} · {outcome.source_kind} · {if outcome.eligible,
                  do: "eligible",
                  else: "ineligible"}
              </p>
            </li>
          </ul>
          <p :if={@run.outcomes == []} class="p-4 text-sm text-base-content/60">
            No outcome reported.
          </p>
        </.panel>

        <.panel title="Feedback">
          <p :if={@run.feedback == []} class="p-4 text-sm text-base-content/60">
            No feedback reported.
          </p><ul>
            <li :for={item <- @run.feedback} class="border-t border-base-300 p-4 text-sm">
              <strong>{item.name}</strong> {item.label || item.score || "recorded"}
              <p :if={item.comment} class="mt-1 text-base-content/60">{item.comment}</p>
            </li>
          </ul>
        </.panel>
        <.panel title="Artifacts">
          <p :if={@run.artifacts == []} class="p-4 text-sm text-base-content/60">
            No artifact metadata reported.
          </p><ul>
            <li :for={item <- @run.artifacts} class="border-t border-base-300 p-4 text-sm">
              <strong>{item.name}</strong><.chip class="ml-2" value={item.kind} /><p
                :if={item.uri}
                class="mt-1 truncate font-mono text-xs text-base-content/60"
              >
                {item.uri}
              </p>
            </li>
          </ul>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  defp decomposition_rows(decomposition) do
    [
      {"Agent", :agent_us},
      {"Harness", :custom_us},
      {"Queue", :queue_us},
      {"Approval", :approval_us},
      {"Retrieval", :retrieval_us},
      {"Tools", :tool_us},
      {"Models", :model_us},
      {"Unattributed", :unattributed_us}
    ]
    |> Enum.map(fn {stage, key} -> %{stage: stage, us: Map.get(decomposition, key)} end)
  end

  defp trace_hex(value), do: Base.encode16(value, case: :lower)
  defp span_hex(value), do: Base.encode16(value, case: :lower)
  defp parent_label(%{parent_span_id: nil}, _spans), do: "root"

  defp parent_label(span, spans) do
    case Enum.find(spans, &(&1.span_id == span.parent_span_id)) do
      nil -> "orphaned parent"
      parent -> "child of #{parent.name}"
    end
  end

  defp span_depth(span, spans), do: span_depth(span, spans, %{})

  defp span_depth(%{parent_span_id: nil}, _spans, _seen), do: 0

  defp span_depth(span, spans, seen) do
    if Map.has_key?(seen, span.span_id) do
      0
    else
      case Enum.find(spans, &(&1.span_id == span.parent_span_id)) do
        nil -> 0
        parent -> 1 + span_depth(parent, spans, Map.put(seen, span.span_id, true))
      end
    end
  end

  defp span_details(span) do
    [
      labeled("operation", span.operation_name),
      labeled("definition", span.definition_name),
      labeled("role", span.agent_role),
      labeled("tool", if(span.kind == "tool", do: span.definition_name)),
      labeled("provider", span.provider_name),
      labeled("model", span.model_name),
      labeled("outcome", span.outcome),
      labeled("reason", span.reason_category)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp labeled(_label, nil), do: nil
  defp labeled(label, value), do: "#{label}: #{value}"

  defp first_delta_label(span, events) do
    events
    |> Enum.find(
      &(&1.owner_span_id == span.span_id and &1.name == "lemieux.provider.first_delta")
    )
    |> case do
      %{attributes: %{"lemieux.duration_ms" => duration}} when is_number(duration) ->
        "first delta: #{IxwayWeb.DurationText.format(duration)}"

      _missing ->
        nil
    end
  end

  # The request a span made: the id the SDK reported on the span, or the
  # one the ledger correlated to it by trace context — the correlation is
  # the authoritative join, and most spans carry no id of their own.
  defp span_request_id(%{gateway_request_id: id}, _correlations) when is_binary(id), do: id

  defp span_request_id(%{span_id: span_id}, correlations) do
    Enum.find_value(correlations, fn
      %{span: %{span_id: ^span_id}, request: %{id: id}} -> id
      _other -> nil
    end)
  end

  defp correlated_model(%{request: request}),
    do: request.resolved_model || request.requested_model

  defp correlated_span_label(%{span: %{name: name, kind: kind}}), do: "#{name} (#{kind})"
  defp correlated_span_label(_missing), do: "unavailable"
  defp span_duration(span), do: DateTime.diff(span.ended_at, span.started_at, :microsecond)

  defp bar_style(span, trace) do
    total =
      max(DateTime.diff(trace.ended_at || trace.started_at, trace.started_at, :microsecond), 1)

    offset = max(DateTime.diff(span.started_at, trace.started_at, :microsecond), 0)
    width = max(span_duration(span), 1)
    "left: #{min(offset * 100 / total, 100)}%; width: #{min(width * 100 / total, 100)}%"
  end

  defp bar_class(span, critical_span_ids) do
    tone =
      cond do
        (span.status_code || 0) > 1 -> "bg-error"
        span.span_id in critical_span_ids -> "bg-secondary ring-2 ring-secondary/30"
        true -> "bg-base-content/40"
      end

    ["absolute top-1 h-4 min-w-px rounded", tone]
  end

  defp orphan_count(spans) do
    ids = MapSet.new(spans, & &1.span_id)
    Enum.count(spans, &(&1.parent_span_id && not MapSet.member?(ids, &1.parent_span_id)))
  end

  defp outcome_value(%{value_type: "boolean", value_boolean: value}), do: to_string(value)
  defp outcome_value(%{value_type: "number", value_number: value}), do: to_string(value)
  defp outcome_value(%{value_type: "text", value_text: value}), do: value
  defp outcome_value(%{value_type: "json", value_json: value}), do: Jason.encode!(value)

  defp display_duration(us), do: IxwayWeb.DurationText.from_us(us)
end
