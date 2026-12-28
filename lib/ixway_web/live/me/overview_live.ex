defmodule IxwayWeb.Me.OverviewLive do
  @moduledoc """
  Personal › Overview (ADR-0212): my spend, requests, saving and outputs this
  period against the one before, where the spend went by model, my recent
  sessions, and how many findings are open.

  Every figure reads my own custody (`Ixway.MyUsage`), including for an owner.
  The window is the URL, through the shared picker (`?window=day|week|month`, a
  custom range, seven days by default) and
  the read runs off the mount (`IxwayWeb.AsyncRead`), so the first paint is
  skeletons shaped like the panels coming.
  """
  use IxwayWeb, :live_view

  alias Ixway.MyUsage
  alias IxwayWeb.{AsyncRead, Breakdown, DataTable, Filters, Terms}
  alias IxwayWeb.Me.Shared

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Overview")
     |> window(Shared.report_window(%{}))
     |> AsyncRead.init()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, socket |> window(Shared.report_window(params)) |> read()}
  end

  # The window's query string is an assign of its own, set with the filter, so
  # the drill links re-render only when the window changes.
  defp window(socket, filter) do
    socket
    |> assign(:filter, filter)
    |> assign(:window_query, Filters.encode(filter, default_window: :week))
    |> assign(
      :findings_query,
      Filters.encode(Shared.findings_window(filter), default_window: :week)
    )
  end

  @impl true
  def handle_event("filter", params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/me?#{Shared.report_params(params)}")}

  def handle_event("clear", _params, socket), do: {:noreply, push_patch(socket, to: ~p"/me")}

  def handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  defp read(socket) do
    caller = socket.assigns.current_scope
    bounds = Filters.period_bounds(socket.assigns.filter)
    findings_window = Shared.findings_window(socket.assigns.filter)

    AsyncRead.start(socket, fn ->
      %{from: from, to: to} = bounds
      models = MyUsage.spend_by_model(caller, from, to)
      summary = MyUsage.summary(caller, bounds)

      %{
        deployment_setup?:
          Ixway.Extensions.setup_flow() != nil and
            "setup" in IxwayWeb.AccessPolicy.configure_areas(caller),
        needs_provider?:
          "providers" in IxwayWeb.AccessPolicy.configure_areas(caller) and
            Ixway.Gateway.Registry.backends() == [],
        summary: summary,
        lead_unit: lead_unit(summary.current.requests, unpriced: summary.current.unpriced),
        tokens: MyUsage.token_totals(caller, from, to),
        models: models,
        model_colors:
          Breakdown.colors(Enum.map(models, &{&1.model || Terms.missing(:model), &1.cost_usd})),
        open_findings: MyUsage.open_findings(caller, Shared.report_bounds(findings_window))
      }
      |> Map.merge(sessions(caller, from, to))
    end)
  end

  # The recent sessions, and which of them open whole for the reader: one
  # someone else also sent requests in leads to the reader's own requests in it.
  defp sessions(caller, from, to) do
    sessions = MyUsage.sessions(caller, from, to, 5)
    refs = for %{id: id} when is_binary(id) <- sessions, do: {:session, id}
    %{sessions: sessions, admitted: IxwayWeb.AccessPolicy.admitted_details(caller, refs)}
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
      active={:my_overview}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="Overview"
          scope={Shared.scope(@filter, requests_count(@read_at, assigns[:summary]), @read_at)}
          ask={%{page: "Personal overview", window: Filters.window_short(@filter)}}
          current_scope={@current_scope}
        >
          <:info label="About your personal overview">
            Requests on keys you own, and nothing else, whatever your role. Each change compares
            with the equally long period before.
          </:info>
        </.page_heading>
        <div class="flex items-center gap-2">
          <AsyncRead.status id="me" loading={@loading?} label="your usage" />
        </div>
      </div>

      <Shared.report_filters filter={@filter} active={false} />

      <AsyncRead.failed id="me-failed" failed={@failed} label="your usage" />
      <Shared.skeleton :if={is_nil(@read_at) and !@failed} id="me-skeleton" label="your usage" />
      <div :if={@read_at && @loading?} class="ix-pending-bar" role="status">
        <span class="sr-only">Refreshing</span>
      </div>

      <div :if={@read_at && @summary.current.requests == 0} id="me-empty">
        <.empty_state :if={@deployment_setup?} reason={:none_yet} title="Finish setup">
          <.link navigate="/configure/setup" class="btn btn-primary btn-sm">Continue setup</.link>
        </.empty_state>
        <.empty_state
          :if={!@deployment_setup? && @needs_provider?}
          reason={:none_yet}
          title="Connect your first provider"
        >
          <p>Connect a local engine, cloud API, or subscription to start serving requests.</p>
          <.link
            navigate={IxwayWeb.Configure.tab_path("providers", "cloud", new: "provider")}
            class="btn btn-primary btn-sm mt-2"
          >Connect a provider</.link>
        </.empty_state>
        <.empty_state
          :if={!@deployment_setup? && !@needs_provider?}
          reason={:window}
          title="Nothing on your keys in this window"
        >
          <.link navigate={~p"/me/keys"} class="link">Your keys</.link>
        </.empty_state>
      </div>

      <div :if={@read_at && @summary.current.requests > 0} id="me-figures" class="space-y-6">
        <%!--
          One hero, by the lead-unit rule: Spend leads while at least half of my
          requests are priced; below that the token tile leads and Spend stays
          as a subtotal with its coverage. The token tile is written twice
          under exclusive `:if`s so the hero is always first.
        --%>
        <div id="me-stats" class="grid gap-3 sm:grid-cols-2 lg:grid-cols-3 xl:grid-cols-5">
          <.my_tokens
            :if={@lead_unit == :tokens}
            tokens={@tokens}
            tone={:hero}
            href={~p"/me/requests?#{@window_query}"}
          />
          <.stat
            id="me-spend"
            href={~p"/me/requests?#{@window_query}"}
            label={spend_label(@lead_unit)}
            icon="hero-banknotes"
            tone={if @lead_unit == :spend, do: :hero, else: :neutral}
            delta={Shared.period_delta(@summary, :spend, :down)}
            hint={@lead_unit == :tokens && priced_coverage(@summary.current)}
          >
            <.money
              compact
              amount={@summary.current.spend}
              unpriced_count={@summary.current.unpriced}
            />
            <:info label="About my spend">
              Priced cost of the requests on your keys. Unpriced requests are counted beside it,
              never as zero.
            </:info>
          </.stat>
          <.my_tokens
            :if={@lead_unit == :spend}
            tokens={@tokens}
            tone={:neutral}
            href={~p"/me/requests?#{@window_query}"}
          />
          <.stat
            id="me-requests"
            href={~p"/me/requests?#{@window_query}"}
            label="Requests"
            icon="hero-arrows-right-left"
            delta={Shared.period_delta(@summary, :requests, :up)}
          >
            <.metric_number value={@summary.current.requests} />
          </.stat>
          <.stat
            id="me-saved"
            href={~p"/me/requests?#{@window_query}"}
            label="Saved vs baseline"
            icon="hero-arrow-trending-down"
            delta={Shared.period_delta(@summary, :saved, :up)}
          >
            <.money compact amount={@summary.current.saved} />
            <:info label="About saved vs baseline">
              Baseline cost minus spend, over your requests priced on both sides.
            </:info>
          </.stat>
          <.stat
            id="me-outputs"
            href={~p"/me/outputs?#{@window_query}"}
            label="Outputs"
            icon="hero-document-check"
            delta={Shared.period_delta(@summary, :outputs, :up)}
          >
            <.metric_number value={@summary.current.outputs} />
          </.stat>
        </div>

        <div class="grid gap-6 xl:grid-cols-2">
          <Breakdown.breakdown
            id="me-models"
            title="Spend by model"
            subtitle={"Mine · #{Filters.window_short(@filter)}"}
            rows={model_rows(@models, @window_query)}
            unit={:usd}
            caption="spend"
            token_caption="input + output"
            token_label="My input plus output by model"
            colors={@model_colors}
            heading="Model"
            measure={Terms.measure(:spend)}
            token_measure="Input + output"
          >
            <:table>
              <.live_component
                module={DataTable}
                id="me-models"
                rows={@models}
                row_id={&(&1.model || Terms.missing(:model))}
                row_drill={&model_href(&1.model, @window_query)}
                sort={{:cost_usd, :desc}}
              >
                <:col :let={row} label="Model" sort={:model}>
                  {row.model || Terms.missing(:model)}
                </:col>
                <:col :let={row} label="Requests" sort={:requests} align="right">
                  {delimit(row.requests)}
                </:col>
                <:col :let={row} label="Spend" sort={:cost_usd} align="right">
                  <.money compact amount={row.cost_usd} />
                </:col>
                <:col :let={row} label="Input + output" sort={:tokens} align="right">
                  <.token_count count={row.tokens} />
                </:col>
              </.live_component>
            </:table>
          </Breakdown.breakdown>

          <.panel title="Recent sessions" subtitle={"Mine · #{Filters.window_short(@filter)}"}>
            <.live_component
              module={DataTable}
              id="me-recent-sessions"
              rows={@sessions}
              row_id={& &1.id}
              row_drill={&Shared.session_href(&1.id, @admitted, :my_overview)}
              sort={{:last_at, :desc}}
            >
              <:col :let={row} label="Session" sort={fn row -> row.purpose end} field={:purpose}>
                <span id={"me-session-#{row.id}-purpose"}>{row.purpose || short(row.id)}</span>
              </:col>
              <:col :let={row} label="Requests" sort={:requests} align="right">
                {delimit(row.requests)}
              </:col>
              <:col :let={row} label={Terms.measure(:last_activity)} sort={:last_at}>
                {IxwayWeb.TimeText.display(row.last_at, :short)}
              </:col>
            </.live_component>
          </.panel>
        </div>

        <.panel title="Findings" subtitle="Mine · open">
          <p class="px-4 py-3">
            <.link
              id="me-open-findings"
              navigate={~p"/me/findings?#{@findings_query}"}
              class="link link-hover tabular-nums"
            >
              {if @open_findings, do: delimit(@open_findings), else: "—"} open {if @open_findings == 1,
                do: "finding",
                else: "findings"} →
            </.link>
          </p>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  defp requests_count(nil, _summary), do: nil
  defp requests_count(_read_at, %{current: %{requests: n}}), do: {n, "request"}

  attr :tokens, :map, required: true
  attr :tone, :atom, required: true
  attr :href, :string, required: true

  # My tokens as the shared tile: Input → Output with the cache-read share.
  defp my_tokens(assigns) do
    ~H"""
    <.token_tile
      id="me-tokens"
      icon="hero-circle-stack"
      tone={@tone}
      href={@href}
      input={@tokens.total_input_tokens}
      output={@tokens.output_tokens}
      cache_read={@tokens.cache_read_tokens}
    >
      <:info label="About my tokens">
        Input and output of the requests on your keys that reported usage. Input includes cache
        reads and writes; the hint is the share of Input read from cache.
      </:info>
    </.token_tile>
    """
  end

  defp spend_label(:tokens), do: "#{Terms.measure(:spend)}, subtotal"
  defp spend_label(:spend), do: Terms.measure(:spend)

  defp priced_coverage(%{requests: requests, unpriced: unpriced}),
    do: "#{delimit(max(requests - unpriced, 0))} of #{delimit(requests)} requests priced"

  defp model_rows(models, query) do
    for row <- models,
        do: %{
          label: row.model || Terms.missing(:model),
          value: row.cost_usd,
          tokens: row.tokens,
          drill: model_href(row.model, query)
        }
  end

  defp model_href(nil, _query), do: nil
  defp model_href(model, query), do: ~p"/me/requests?#{Map.put(query, "model", model)}"

  defp short(id), do: String.slice(id, 0, 8)
end
