defmodule IxwayWeb.TurnLive.Index do
  @moduledoc """
  Every labeled turn, one row each — the landing for the aggregate tables
  that resolve to *sets of turns* (category mix, keywords, clusters,
  repeated tasks, debt cards, spend by purpose and by product kind), which
  until this page had nowhere to open (ADR-0067 R7).

  ## The filter is the URL

  Window, the turn's activity, domain and keywords, a work-product kind, a
  tool it called, a prompt cluster, a repeated opening text, its session,
  and — through the request that opened the turn — key, model, backend,
  person and org unit. Read by `IxwayWeb.Filters`, applied by
  `Ixway.Observe.Extract.Insights.turns/2` on the `:turns` bindings. A
  badge on a row re-filters this page (`patch`); the row itself opens the
  turn on its session's timeline (`IxwayWeb.Drill`).

  ## What a row shows

  The label — summary, activity · domain, keywords — is the turn tier's
  and is marked inferred like everywhere else the labeler speaks. Tokens
  and cost are what the requests *serving* the turn were billed; an
  unpriced request among them is a badge, never a $0. Unlabeled turns are
  not listed: the heading states coverage the way `/insights` does, so a
  short list reads as a labeling gap rather than as the population.

  Sort and page are assigns, never the URL — how one reader reads, not
  what the page shows — and both reset on a filter change. The read is
  capped at the most recent five hundred, stated in the heading like
  `/sessions` states its own cap.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  alias Ixway.Observe.Extract.Insights
  alias Ixway.Query.Filter
  alias IxwayWeb.{Drill, Filters, Labeling, ScopeLine, Terms}
  alias IxwayWeb.TimeText

  @turns_limit 500

  # This page's allowlist, and how its URL is read. See `IxwayWeb.Filters`.
  @dims [
          :window,
          :activity,
          :domain,
          :keyword,
          :kind,
          :tool,
          :cluster,
          :recurrence,
          :session,
          :id,
          :key,
          :model,
          :backend,
          :org_unit,
          :principal
        ] ++ [:work_repository]
  @filter_opts [entity: :turns, default_window: :week]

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
     |> assign(:page_title, "Turns")
     |> assign(:turns_limit, @turns_limit)
     |> assign(:dims, @dims)
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.list_presets())
     |> assign(:read_at, nil)
     # A configuration fact: whether an empty list is waiting or switched off.
     |> assign(:labeling, Labeling.state())
     |> assign(:options, Filters.options_for(@dims, :turns))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filter = Filters.parse(params, @dims, @filter_opts)

    {:noreply,
     socket
     |> assign(:filter, filter)
     |> assign(:via, Filters.via(params))
     |> assign(:turns, Insights.turns(filter, limit: @turns_limit))
     |> assign(:coverage, Insights.turn_coverage(filter))
     |> assign(:read_at, DateTime.utc_now())}
  end

  defp authorized_handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket, to: ~p"/turns?#{Filters.to_params(params, @dims, @filter_opts)}")}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/turns")}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:turns}
      filter={@filter}
    >
      <.page_heading
        title="Turns"
        id="turns-live"
        scope={scope_line(@filter, @coverage, @read_at)}
        ask={%{page: "Turns", window: Filters.window_short(@filter)}}
        current_scope={@current_scope}
        views={@saved_views}
      >
        <:info label="About turns">
          The labeled turns in the window. A row opens the turn on its session's timeline; a
          badge narrows this list.
        </:info>
      </.page_heading>
      <Layouts.page_tabs active={:turns} filter={@filter} />

      <%!--
        The labeled count is the scope line's and is not repeated here. What
        the heading cannot say is how many turns the labeler has not reached,
        so this states the whole, and the cap: the pager shows a total, and a
        total that is really a limit reads as "this is every turn".
      --%>
      <p class="text-sm text-base-content/70">
        <span id="turns-coverage">{delimit(@coverage.turns)} turns, labeled or not</span>
        <span :if={@coverage.labeled > @turns_limit}>, the {@turns_limit} most recent listed</span>
      </p>

      <.filter_bar
        primary={[:activity, :kind, :model, :backend, :principal]}
        id="turn-filters"
        dims={@dims}
        filter={@filter}
        opts={@filter_opts}
        options={@options}
        presets={Filters.presets_with(@presets, @filter)}
      />

      <.scope_banner
        filter={@filter}
        opts={@filter_opts}
        via={@via}
        clear={~p"/turns"}
        options={@options}
      />

      <%!--
        Every row here is a label, so labeling being off is the first thing
        to say — above the list, whether or not older labels fill it.
      --%>
      <Labeling.notice
        :if={@labeling == :off}
        reader={IxwayWeb.AccessPolicy.link_admission(@current_scope)}
        id="turns-labeling-off"
        topic={:turns_pending}
        state={:off}
      />

      <.panel>
        <div :if={@turns == []} id="turns-empty">
          <.empty_state
            reason={turns_empty_reason(@labeling, @coverage, @filter, @filter_opts)}
            title="No labeled turns"
          >
            <%= cond do %>
              <% @labeling == :off -> %>
                <span>No turn is labeled while labeling is off.</span>
              <% @coverage.turns > 0 -> %>
                <span>{delimit(@coverage.turns)} turns here, none labeled yet.</span>
                <Labeling.notice
                  reader={IxwayWeb.AccessPolicy.link_admission(@current_scope)}
                  id="turns-labeling-pending"
                  topic={:turns_pending}
                  state={:on}
                  variant="plain"
                  class="mt-2 text-left"
                />
              <% Filters.narrowed?(@filter, @filter_opts) -> %>
              <% true -> %>
                <span>No turns recorded {Filters.window_label(@filter)}.</span>
            <% end %>
          </.empty_state>
        </div>

        <%!--
          The summary is the anchor; the row opens the same place; the badges
          re-filter this page rather than leaving it (`patch`, same LiveView).
        --%>
        <.turns_table
          :if={@turns != []}
          rows={@turns}
          ctx={%{window: @filter.time_range, via: :turns}}
          filter={@filter}
          via={@via}
        />
      </.panel>
    </Layouts.app>
    """
  end

  defp scope_line(filter, coverage, read_at),
    do: ScopeLine.read(filter, {coverage.labeled, "labeled turn"}, read_at)

  attr :rows, :list, required: true
  attr :ctx, :map, required: true
  attr :filter, :any, required: true
  attr :via, :any, required: true

  # A function component, so the table's slots close over only what its
  # cells read rather than the whole page's assigns.
  defp turns_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="turns-table"
      rows={@rows}
      row_id={& &1.turn_id}
      row_drill={&turn_href(&1, @ctx)}
      sort={{:started_at, :desc}}
      row_height={64}
    >
      <:col :let={row} label="Turn" sort={:summary} width={320}>
        <span title={row.summary} class="block truncate">
          <span class="text-base-content/30">✦</span> {row.summary}
        </span>
      </:col>
      <:col :let={row} label="#" sort={:seq} align="right" class="is-num" width={64}>
        <span class="text-base-content/60">{row.seq}</span>
      </:col>
      <:col :let={row} label="Activity · domain" sort={:activity} width={220}>
        <span class="whitespace-nowrap">
          <.link
            id={"turn-#{row.turn_id}-activity"}
            patch={refilter(@filter, :activity, row.activity, @via)}
            class="badge badge-ghost badge-sm"
          >
            <.term axis={:activity} value={row.activity} />
          </.link>
          <span class="text-base-content/30">·</span>
          <.link
            id={"turn-#{row.turn_id}-domain"}
            patch={refilter(@filter, :domain, row.domain, @via)}
            class="badge badge-ghost badge-sm"
          >
            <.term axis={:domain} value={row.domain} />
          </.link>
        </span>
      </:col>
      <:col :let={row} label="Keywords" field={:keywords} width={220}>
        <span class="flex flex-wrap gap-1">
          <.link
            :for={keyword <- Enum.take(row.keywords, 3)}
            patch={refilter(@filter, :keyword, keyword, @via)}
            class="badge badge-ghost badge-xs"
            title={"Only turns tagged #{keyword}"}
          >
            {keyword}
          </.link>
          <span
            :if={length(row.keywords) > 3}
            class="badge badge-ghost badge-xs"
            title={Enum.join(Enum.drop(row.keywords, 3), ", ")}
          >
            +{length(row.keywords) - 3}
          </span>
        </span>
      </:col>
      <:col
        :let={row}
        label="Session"
        field={:session}
        sort={&(&1.asserted_key || &1.session_id)}
        width={200}
      >
        <.short_id
          id={"turn-#{row.turn_id}-session"}
          value={row.asserted_key || row.session_id}
          length={12}
          href={Drill.to({:session, row.session_id}, @ctx)}
        />
        <span
          :if={row.purpose}
          title={row.purpose}
          class="mt-0.5 block truncate text-xs text-base-content/60"
        >
          {row.purpose}
        </span>
      </:col>
      <:col
        :let={row}
        label={IxwayWeb.Terms.produced(:work_product)}
        sort={:products}
        align="right"
        class="is-num"
      >
        <span id={"turn-#{row.turn_id}-products"}>
          {delimit(row.products)}
        </span>
      </:col>
      <:col
        :let={row}
        label={IxwayWeb.RequestComponents.token_header()}
        sort={:tokens}
        align="right"
        class="is-num whitespace-nowrap"
      >
        <span id={"turn-#{row.turn_id}-tokens"} title={IxwayWeb.RequestComponents.token_hint()}>
          <.token_count count={row.input_tokens} />
          <span class="text-base-content/30">→</span>
          <.token_count count={row.output_tokens} />
        </span>
      </:col>
      <:col :let={row} label={Terms.measure(:cost)} sort={:cost_usd} align="right" class="is-num">
        <span id={"turn-#{row.turn_id}-cost"}>
          <.money amount={row.cost_usd} unit unpriced_count={row.unpriced} />
        </span>
      </:col>
      <:col :let={row} label={Terms.measure(:time)} sort={:started_at} class="font-mono text-xs">
        <span class="text-base-content/60">{TimeText.display(row.started_at, :short)}</span>
      </:col>
    </.live_component>
    """
  end

  defp turn_href(row, ctx), do: Drill.to({:session, row.session_id, turn: row.turn_id}, ctx)

  # A badge narrows to its own value, replacing whatever the field held.
  defp refilter(filter, field, value, via) do
    Filters.link(
      ~p"/turns",
      filter |> Filter.drop(field) |> Filter.put({field, :eq, value}),
      Keyword.put(@filter_opts, :via, via)
    )
  end

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end

  # A turn table is empty because labeling is off or behind, or because the
  # filters or the window hold nothing.
  defp turns_empty_reason(:off, _coverage, _filter, _opts), do: :none_yet
  defp turns_empty_reason(_labeling, %{turns: turns}, _filter, _opts) when turns > 0, do: :pending

  defp turns_empty_reason(_labeling, _coverage, filter, opts),
    do: Filters.empty_reason(filter, opts)
end
