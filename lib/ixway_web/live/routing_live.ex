defmodule IxwayWeb.RoutingLive do
  @moduledoc """
  Why each request went where it did.

  Explainable routing is a differentiator, and the bar is specific: not "we
  log the choice" but **replay fidelity** — enough recorded state to evaluate
  an alternative policy retroactively, without a holdout.

  That bar is met by recording, at the decision point, the state **every**
  candidate was in — including the ones no attempt reached, which are exactly
  the ones an alternative policy would have picked. In-flight depth,
  saturation latch, predicted wait, the SLO in force, and whether the model
  could have served the request at all.

  Those are ephemeral ETS values, gone within seconds. Uncaptured they are
  unrecoverable at any price, which is the same argument that applies to
  `inflight_at_dispatch`.

  ## Staying current

  The page follows `Ixway.Observe.tail_topic/0`, but it is the one dashboard
  that cannot fold the tail payload into what it renders: the broadcast
  carries the *settlement* of a request, not its `routing_decision`, and the
  decision — candidate states, exclusions, per-attempt outcomes — is the
  entire content of this page. There is nothing to fold, so the tail is used
  only as a **hint that the ledger has moved**, and the list is re-read.

  That re-read is throttled (`@refresh_ms`), which is what keeps the cost off
  the traffic curve: a burst of a hundred settled requests costs one query per
  viewer per window, not one per request per viewer. It is also incremental:
  the query asks only for rows inserted after the newest one shown (less a
  few seconds of slack, deduplicated by id) and the page prepends them,
  trimmed to the page size. The new rows still come through the SQL filter,
  so `interesting_only` stays honest — there is no second, in-memory copy of
  the predicate to drift. A filter or toggle change reloads the whole window.

  ## The filter is the URL

  Window, backend, model, requested model, outcome (how an attempt ended —
  `Ledger.routing_outcome_clause/4` reads the decision's attempts), key,
  and the person or org unit the requests attribute to (ADR-0065), read
  by `IxwayWeb.Filters` and applied by `Ledger.routing/1`. The reload
  re-queries with the filter still in assigns, so a settlement never
  widens a narrowed page.

  `?profile=` is the page's own param, not a filter dimension: the routing
  profile (`Ixway.Gateway.Intent`) whose decisions to show, which is where a
  profile's "Decisions" link on Traffic flow lands. It rides along through
  every filter change the way `/composition`'s focused tool does, and a
  page opened on one profile shows all of its decisions rather than only the
  ones with a real choice.

  ## Reading a decision

  A summary of the outcomes in view sits above the list and narrows it. Every
  row leads with `IxwayWeb.RoutingVerdict`'s outcome word and short headline,
  then the attempts as a step sequence; the verdict's notes, candidate states
  and exclusions sit in disclosures beneath.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents
  import IxwayWeb.RequestComponents, only: [session_href: 1]

  alias Ixway.Observe.Ledger
  alias Ixway.Query.Filter

  alias IxwayWeb.{
    AccessPolicy,
    Breakdown,
    Charts,
    Drill,
    Filters,
    RoutingVerdict,
    ScopeLine,
    Terms
  }

  alias IxwayWeb.Configure.PricingInspector
  alias IxwayWeb.TimeText

  # This page's allowlist, and how its URL is read. See `IxwayWeb.Filters`.
  # `routing_outcome` spells as `outcome`: how an attempt ended. The
  # "interesting only" toggle stays in assigns — it is how one reader reads
  # the list, not a slice of the population.
  @dims [
          :window,
          :backend,
          :model,
          :requested_model,
          :routing_outcome,
          :key,
          :org_unit,
          :principal
        ] ++ [:work_repository]
  @filter_opts [entity: :requests, default_window: :week, page_params: ["profile"]]

  # The Gateway space's presets. A link that carries 30d or All still opens on
  # it: the picker keeps an incoming window that is not in the set.

  @doc """
  The page's allowlist and codec options, for a reader that parses its URL
  the way it does — the tab strip, which carries into this page only what
  it reads (`IxwayWeb.Layouts.page_tabs/1`).
  """
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  @limit 100

  # Long enough that a busy gateway collapses many settlements into one query,
  # short enough that the page still reads as live.
  @refresh_ms 1_000

  # Rows from a peer node or a batch can land a little behind the newest
  # `inserted_at` already shown; the overlap is deduplicated by id.
  @slack_seconds 5

  @impl true
  def mount(params, _session, socket) do
    decisions? = AccessPolicy.gateway_metadata?(socket.assigns.current_scope)

    if decisions? and connected?(socket),
      do: Phoenix.PubSub.subscribe(Ixway.PubSub, Ixway.Observe.tail_topic())

    {:ok,
     socket
     |> assign(:page_title, "Routing")
     |> assign(:decisions?, decisions?)
     |> assign(:selection, PricingInspector.defaults())
     |> assign(:filter, nil)
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.gateway_presets())
     # A reader arriving from one routing profile asked for its decisions,
     # including the ones where it had only one target to send.
     |> assign(:interesting_only, is_nil(profile_param(params)))
     |> assign(:refresh_pending, false)
     |> assign(:updated_at, nil)
     |> assign(:tone, nil)
     |> assign(:paging, %{"decisions" => Pagination.new()})}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    if AccessPolicy.routing_prices?(socket.assigns.current_scope),
      do: activity(socket, params),
      else: {:noreply, push_navigate(socket, to: ~p"/configure/routing")}
  end

  defp activity(socket, params) do
    socket =
      socket
      |> assign_new(:inspector, fn -> PricingInspector.load(socket.assigns.selection) end)
      |> assign(:can_configure, AccessPolicy.configure_pricing?(socket.assigns.current_scope))

    {:noreply, if(socket.assigns.decisions?, do: load_decisions(socket, params), else: socket)}
  end

  defp load_decisions(socket, params) do
    profile = profile_param(params)

    socket
    |> Filters.assign_reader_dims(@dims, :requests)
    |> then(&assign(&1, :filter, Filters.parse(params, &1.assigns.dims, @filter_opts)))
    |> assign(:via, Filters.via(params))
    |> assign(:profile, profile)
    |> assign(:clear, clear_path(profile))
    # A narrower filter has fewer pages than the reader may be on.
    |> update(:paging, &Pagination.apply_event(&1, %{"table" => "decisions", "page" => 1}))
    |> load()
  end

  defp authorized_handle_event("inspect", params, socket) do
    selection = PricingInspector.select(socket.assigns.selection, params)
    {:noreply, assign(socket, selection: selection, inspector: PricingInspector.load(selection))}
  end

  defp authorized_handle_event("filter", params, socket) do
    params = with_profile(Filters.to_params(params, socket.assigns.dims, @filter_opts), socket)
    {:noreply, push_patch(socket, to: ~p"/routing?#{params}")}
  end

  # Clearing the filter bar keeps the routing profile; its own chip removes it.
  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: socket.assigns.clear)}

  defp authorized_handle_event("toggle", _params, socket) do
    # Back to the first page: the filter changes which decisions exist, and the
    # ones it just revealed are at the top of a different list.
    {:noreply,
     socket
     |> update(:interesting_only, &(not &1))
     |> update(:paging, &Pagination.apply_event(&1, %{"table" => "decisions", "page" => 1}))
     |> load()}
  end

  # The summary's legend narrows the list to one outcome; the same word again
  # (or an empty one) widens it. It only ever reads what is already loaded.
  defp authorized_handle_event("select", %{"tone" => word}, socket) do
    tone = Enum.find(RoutingVerdict.tones(), &(Atom.to_string(&1) == word))
    tone = if tone == socket.assigns.tone, do: nil, else: tone

    {:noreply,
     socket
     |> assign(:tone, tone)
     |> update(:paging, &Pagination.apply_event(&1, %{"table" => "decisions", "page" => 1}))}
  end

  defp authorized_handle_event(event, params, socket) when event in ~w(paginate page_size) do
    {:noreply, update(socket, :paging, &Pagination.apply_event(&1, params))}
  end

  @impl true
  def handle_info({:gateway_request, _row}, socket) do
    {:noreply, schedule_refresh(socket)}
  end

  def handle_info(:refresh, %{assigns: %{decisions?: false}} = socket), do: {:noreply, socket}

  def handle_info(:refresh, socket) do
    {:noreply, socket |> assign(:refresh_pending, false) |> refresh()}
  end

  # Trailing-edge throttle: the first settlement after a refresh arms a timer,
  # every settlement inside that window folds into the same timer. One query
  # per window per viewer, whatever the request rate.
  defp schedule_refresh(%{assigns: %{refresh_pending: true}} = socket), do: socket

  defp schedule_refresh(socket) do
    Process.send_after(self(), :refresh, @refresh_ms)
    assign(socket, :refresh_pending, true)
  end

  defp load(socket) do
    requests = read(socket, [])

    socket
    |> assign(:requests, requests)
    |> assign(:updated_at, DateTime.utc_now())
    |> assign(:newest_inserted, newest_inserted(requests, nil))
  end

  # Only what was written since the newest row shown; a page with nothing
  # shown yet has no cursor and reads the window.
  defp refresh(%{assigns: %{newest_inserted: nil}} = socket), do: load(socket)

  defp refresh(%{assigns: %{requests: shown, newest_inserted: newest}} = socket) do
    since = DateTime.add(newest, -@slack_seconds, :second)
    fresh = read(socket, inserted_after: since)
    known = MapSet.new(shown, & &1.id)

    merged =
      fresh
      |> Enum.reject(&MapSet.member?(known, &1.id))
      |> Kernel.++(shown)
      |> Enum.sort_by(& &1.requested_at, {:desc, DateTime})
      |> Enum.take(@limit)

    socket
    |> assign(:requests, merged)
    |> assign(:updated_at, DateTime.utc_now())
    |> assign(:newest_inserted, newest_inserted(fresh, newest))
  end

  defp read(socket, opts) do
    Ledger.routing(
      [
        interesting_only: socket.assigns.interesting_only,
        limit: @limit,
        filter: socket.assigns.filter,
        intent: socket.assigns.profile
      ] ++ opts
    )
  end

  defp newest_inserted(rows, acc) do
    Enum.reduce(rows, acc, fn
      %{inserted_at: %DateTime{} = at}, nil -> at
      %{inserted_at: %DateTime{} = at}, acc -> if DateTime.after?(at, acc), do: at, else: acc
      _row, acc -> acc
    end)
  end

  defp profile_param(params) do
    case params["profile"] do
      profile when is_binary(profile) and profile != "" -> profile
      _none -> nil
    end
  end

  defp clear_path(nil), do: ~p"/routing"
  defp clear_path(profile), do: ~p"/routing?#{[profile: profile]}"

  defp with_profile(params, %{assigns: %{profile: nil}}), do: params

  defp with_profile(params, %{assigns: %{profile: profile}}),
    do: Map.put(params, "profile", profile)

  # The profile chip's ✕: the same filter and origin, every profile.
  defp without_profile(filter, via),
    do: Filters.link(~p"/routing", filter, Keyword.put(@filter_opts, :via, via))

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:routing}
      filter={@filter}
    >
      <.page_heading
        title="Routing"
        id="routing-live"
        live={@decisions?}
        ask={(@decisions? && ask_context(@filter, @profile)) || nil}
        current_scope={@current_scope}
        views={(@decisions? && @saved_views) || nil}
      >
        <:info :if={@decisions?} label="About routing decisions">
          Why each request went where it did, with the state of every candidate when it was
          decided, including the ones no attempt reached. That state is live gateway memory,
          gone seconds later unless recorded here.
        </:info>
      </.page_heading>
      <IxwayWeb.Configure.TabNav.routing current_scope={@current_scope} current="activity" />
      <.decisions
        :if={@decisions?}
        requests={@requests}
        updated_at={@updated_at}
        tone={@tone}
        interesting_only={@interesting_only}
        dims={@dims}
        filter={@filter}
        filter_opts={@filter_opts}
        options={@options}
        presets={@presets}
        via={@via}
        clear={@clear}
        profile={@profile}
        paging={@paging["decisions"]}
      />
      <PricingInspector.page inspector={@inspector} can_configure={@can_configure} />
    </Layouts.app>
    """
  end

  defp decisions(assigns) do
    visible = filter_tone(assigns.requests, assigns.tone)
    {decisions, decisions_page} = Pagination.page(visible, assigns.paging)

    assigns =
      assign(assigns,
        paged_requests: decisions,
        decisions_page: decisions_page,
        summary: summarize(assigns.requests)
      )

    ~H"""
    <section id="routing-decisions" class="space-y-4">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h2 class="text-lg font-semibold">Routing decisions</h2>
          <p class="page-scope text-xs tabular-nums text-muted">
            {scope_line(@filter, @requests, @updated_at)}
          </p>
        </div>
        <div class="flex items-center gap-1">
          <label class="label cursor-pointer gap-2">
            <input
              id="interesting-toggle"
              type="checkbox"
              class="toggle toggle-sm"
              checked={@interesting_only}
              phx-click="toggle"
            />
            <span class="label-text text-sm">Contested only</span>
          </label>
          <.info id="routing-contested-info" label="About contested decisions">
            Shows decisions with multiple candidates, an excluded candidate, or more than one routing attempt.
            Turn this off to include straightforward, single-target decisions.
          </.info>
        </div>
      </div>
      <Layouts.page_tabs active={:routing} filter={@filter} />

      <.filter_bar
        primary={[:model, :backend, :routing_outcome, :principal, :org_unit]}
        id="routing-filters"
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
        clear={@clear}
        options={@options}
      />

      <div :if={@profile} class="flex flex-wrap items-center gap-2">
        <span id="routing-profile-chip" class="badge badge-primary badge-outline gap-1.5 py-3">
          Routing profile: <span class="font-mono">{@profile}</span>
          <.link
            id="routing-profile-chip-remove"
            patch={without_profile(@filter, @via)}
            class="inline-flex"
            aria-label="Show decisions from every routing profile"
            title="Show decisions from every routing profile"
          >
            <.icon name="hero-x-mark" class="size-3.5" />
          </.link>
        </span>
      </div>

      <.outcome_summary :if={@requests != []} summary={@summary} tone={@tone} />

      <.panel>
        <div :if={@requests == []}>
          <.empty_state
            :if={is_nil(@profile)}
            reason={if(@interesting_only, do: :filtered, else: :none_yet)}
            title={if @interesting_only, do: "No contested decisions", else: "No decisions yet"}
          >
            <:action :if={!@interesting_only}>
              <.link navigate={IxwayWeb.Configure.path("routing")} class="link">
                Add a second target
              </.link>
            </:action>
          </.empty_state>
          <.empty_state
            :if={@profile}
            reason={:filtered}
            title="No decisions from this profile"
          >
            <:action>
              <.link patch={without_profile(@filter, @via)} class="link">Show every profile</.link>
            </:action>
          </.empty_state>
        </div>

        <div :if={@requests != [] and @paged_requests == []} class="p-4">
          <.empty_state reason={:filtered} title="No decisions with this outcome">
            <:action>
              <button type="button" phx-click="select" phx-value-tone="" class="link">
                Show every outcome
              </button>
            </:action>
          </.empty_state>
        </div>

        <div :if={@paged_requests != []} class="divide-y divide-base-300">
          <div :for={request <- @paged_requests} id={"routing-#{request.id}"} class="p-4">
            <div class="flex flex-wrap items-center gap-2">
              <span
                class="font-mono text-xs text-base-content/60"
                title={TimeText.format(request.requested_at, :second)}
              >
                {TimeText.display(request.requested_at, :short)}
              </span>
              <.status_badge status={request.status} http_status={request.http_status} />
              <span class="font-medium">{request.requested_model}</span>
              <.icon
                :if={request.resolved_model != request.requested_model}
                name="hero-arrow-right"
                class="size-3 text-base-content/40"
              />
              <span :if={request.resolved_model != request.requested_model}>
                {request.resolved_model}
              </span>
              <%!--
                The conversation the decision was made inside, when
                derivation has placed it in one, else its asserted key's
                ledger — and the request's own page.
              --%>
              <.short_id
                id={"routing-#{request.id}-session"}
                value={request.session_id}
                href={session_href(request)}
                class="ml-auto"
              />
              <.drill
                id={"routing-#{request.id}-drill"}
                href={Drill.to({:request, request.id}, %{via: :routing})}
                kind={:detail}
                label="Open request"
              />
            </div>

            <.verdict_line id={"routing-#{request.id}-verdict"} decision={request.routing_decision} />

            <ol
              :if={attempts(request.routing_decision) != []}
              id={"routing-#{request.id}-attempts"}
              class="mt-2 flex flex-wrap items-center gap-x-1.5 gap-y-1"
              aria-label="Attempts, in order"
            >
              <%= for {attempt, index} <- Enum.with_index(attempts(request.routing_decision), 1) do %>
                <li :if={index > 1} class="list-none text-base-content/40" aria-hidden="true">
                  <.icon name="hero-arrow-right-micro" class="size-3.5" />
                </li>
                <li class="flex items-center gap-1.5 text-sm">
                  <span class="font-mono text-xs text-base-content/60">{index}</span>
                  <%!-- Open the fleet card or, for a retired backend, its request history. --%>
                  <.link
                    :if={backend_href(attempt["target"])}
                    navigate={backend_href(attempt["target"])}
                    class="badge badge-ghost badge-sm font-mono link-hover"
                    title="This backend on the fleet page"
                  >
                    {target_label(attempt["target"])}
                  </.link>
                  <span
                    :if={is_nil(backend_href(attempt["target"]))}
                    class="badge badge-ghost badge-sm font-mono"
                  >
                    {target_label(attempt["target"])}
                  </span>
                  <.status_badge status={outcome(attempt)} kind={:attempt} />
                  <.chip
                    :if={outcome(attempt)["legacy"]}
                    title="Recorded before outcomes were structured: the kind is the whole record"
                  >
                    Older record
                  </.chip>
                </li>
              <% end %>
            </ol>

            <.disclosure
              :if={is_map(request.routing_decision)}
              id={"routing-#{request.id}-why"}
              summary="Why"
              class="mt-2"
            >
              <.fact_list>
                <:item
                  :for={{label, value} <- RoutingVerdict.facts(request.routing_decision)}
                  label={label}
                >
                  {value}
                </:item>
                <:item
                  :for={{attempt, index} <- Enum.with_index(attempts(request.routing_decision), 1)}
                  :if={attempt_gloss(attempt) != ""}
                  label={"Attempt #{index}"}
                >
                  {target_label(attempt["target"])}: {attempt_gloss(attempt)}
                </:item>
              </.fact_list>
            </.disclosure>

            <.disclosure
              :if={candidate_states(request.routing_decision) != []}
              id={"routing-#{request.id}-evidence"}
              summary="Candidates"
              count={length(candidate_states(request.routing_decision))}
              class="mt-1"
            >
              <div class="overflow-x-auto">
                <%!-- sort: none — a handful of candidates in recorded order --%>
                <table id={"routing-#{request.id}-candidates"} class="table table-xs">
                  <thead>
                    <tr>
                      <th>Candidate</th>
                      <th class="text-right">In flight</th>
                      <th>Wait vs SLO</th>
                      <th>Status</th>
                      <th>Cost basis</th>
                    </tr>
                  </thead>
                  <tbody>
                    <%!--
                    A candidate is a backend and a model: the backend's page
                    is its fleet card, the pair's is composition narrowed to
                    both, under this page's window.
                  --%>
                    <tr :for={
                      {state, i} <- Enum.with_index(candidate_states(request.routing_decision))
                    }>
                      <td class="font-mono text-xs">
                        <.link navigate={backend_href(state)} class="link link-hover">
                        {state["backend"]}
                      </.link>/<.link
                          navigate={composition_href(state, @filter)}
                          class="link link-hover"
                        >{state["model"]}</.link>
                      </td>
                      <td class="text-right tabular-nums">
                        <Charts.meter
                          :if={is_number(state["inflight"]) and is_number(state["max_parallel"])}
                          id={"routing-#{request.id}-load-#{i}"}
                          value={state["inflight"]}
                          limit={state["max_parallel"]}
                          unit={:count}
                          label="In flight"
                          size={:compact}
                        />
                        <span :if={
                          not (is_number(state["inflight"]) and is_number(state["max_parallel"]))
                        }>
                          {delimit(state["inflight"])}
                        </span>
                      </td>
                      <td class="min-w-40">
                        <Charts.meter
                          :if={is_number(state["predicted_wait_ms"]) and is_number(state["slo_ms"])}
                          id={"routing-#{request.id}-wait-#{i}"}
                          value={state["predicted_wait_ms"]}
                          limit={state["slo_ms"]}
                          unit={:ms}
                          label="Wait vs SLO"
                        />
                        <.duration
                          :if={
                            not (is_number(state["predicted_wait_ms"]) and is_number(state["slo_ms"]))
                          }
                          ms={state["predicted_wait_ms"]}
                        />
                      </td>
                      <td>
                        <div class="flex flex-wrap gap-1">
                          <span :if={state["diverting"]} class="badge badge-warning badge-xs">
                            Latched
                          </span>
                          <span :if={state["missing_capability"]} class="badge badge-error badge-xs">
                            No {state["missing_capability"]}
                          </span>
                          <.chip
                            :if={is_nil(state["missing_capability"])}
                            value={state["capability_provenance"]}
                            title="Unknown never means unsupported: a model nobody has checked is allowed everything"
                          />
                        </div>
                      </td>
                      <td class="text-xs text-base-content/60">
                        {Terms.humanize(state["cost_basis"])}
                      </td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </.disclosure>

            <.disclosure
              :if={excluded(request.routing_decision) != []}
              id={"routing-#{request.id}-excluded"}
              summary="Excluded"
              count={length(excluded(request.routing_decision))}
              class="mt-1"
            >
              <div class="overflow-x-auto">
                <%!-- sort: none — exclusions in recorded order; the target opens its fleet card --%>
                <table id={"routing-#{request.id}-exclusions"} class="table table-xs">
                  <thead>
                    <tr>
                      <th>Target</th>
                      <th>Reason</th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr :for={exclusion <- excluded(request.routing_decision)}>
                      <td class="font-mono text-xs">
                        <.link
                          navigate={backend_href(exclusion["target"])}
                          class="link link-hover"
                        >
                          {elem(RoutingVerdict.exclusion_parts(exclusion), 0)}
                        </.link>
                      </td>
                      <td>{elem(RoutingVerdict.exclusion_parts(exclusion), 1)}</td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </.disclosure>
          </div>
        </div>

        <.pager meta={@decisions_page} table="decisions" />
      </.panel>
    </section>
    """
  end

  defp scope_line(filter, requests, updated_at) do
    ScopeLine.live({length(requests), "decision"}, updated_at,
      extra: [Filters.window_short(filter)]
    )
  end

  defp ask_context(filter, profile) do
    base = %{page: "Routing", window: Filters.window_label(filter)}
    if profile, do: Map.put(base, :profile, profile), else: base
  end

  defp attempts(%{"attempts" => attempts}) when is_list(attempts), do: attempts
  defp attempts(_decision), do: []

  defp excluded(%{"excluded" => excluded}) when is_list(excluded), do: excluded
  defp excluded(_decision), do: []

  defp target_label(target), do: RoutingVerdict.target_label(target) || "Unknown target"

  defp backend_href(%{"backend" => backend}), do: Drill.to({:backend, backend}, %{via: :routing})
  defp backend_href(_target), do: nil

  defp composition_href(%{"backend" => backend, "model" => model}, filter) do
    Drill.to(
      {:composition,
       Filter.new(:requests)
       |> Filter.put({:model, :eq, model})
       |> Filter.put({:backend, :eq, backend})},
      %{window: filter.time_range, via: :routing}
    )
  end

  defp composition_href(_state, _filter), do: nil

  defp candidate_states(%{"candidate_states" => states}) when is_list(states), do: states
  defp candidate_states(_decision), do: []

  # Rows written before outcomes were structured stored `inspect/1` output.
  # There is no migration for them — `routing_decision` is written once at
  # settlement and derivation never rewrites it — so the reader carries both
  # shapes permanently. This is the general hazard of changing a JSONB
  # serialization: the old shape is already on disk and will outlive the code
  # that wrote it.
  defp outcome(%{"outcome" => %{"kind" => _kind} = outcome}), do: outcome

  defp outcome(%{"outcome" => legacy}) when is_binary(legacy),
    do: %{"kind" => legacy, "legacy" => true}

  defp outcome(_attempt), do: %{"kind" => "unrecorded"}

  attr :id, :string, required: true
  attr :decision, :map, required: true

  # The verdict leads the row: the attempts and candidate states below it are
  # the evidence for a stated answer rather than a puzzle to assemble.
  defp verdict_line(assigns) do
    assigns = assign(assigns, :summary, RoutingVerdict.summarize(assigns.decision))

    ~H"""
    <p id={@id} class="mt-2 flex flex-wrap items-center gap-2 text-sm">
      <span class={["badge badge-sm gap-1", tone_badge_class(@summary.tone)]}>
        <.icon name={tone_icon(@summary.tone)} class="size-3" />
        {RoutingVerdict.tone_label(@summary.tone)}
      </span>
      <span>{RoutingVerdict.short_headline(@decision)}</span>
    </p>
    """
  end

  attr :summary, :map, required: true
  attr :tone, :atom, default: nil

  # Outcome mix of the decisions loaded: the shared breakdown panel, with the
  # legend as its control (it is also the filter). Words and counts carry the
  # meaning, not the colour.
  defp outcome_summary(assigns) do
    ~H"""
    <div id="routing-summary">
      <Breakdown.breakdown
        id="routing-outcomes"
        title="Outcomes"
        subtitle={"#{delimit(@summary.count)} in view"}
        rows={@summary.rows}
        unit={:count}
        total={@summary.count}
        caption="decisions"
        colors={@summary.colors}
        heading="Outcome"
        measure="Decisions"
        empty_title="No decisions in view"
      >
        <:controls>
          <div class="flex flex-wrap gap-2 px-4 pt-3">
            <button
              :for={row <- @summary.rows}
              type="button"
              id={"routing-summary-#{row.key}"}
              phx-click="select"
              phx-value-tone={row.key}
              aria-pressed={to_string(@tone == row.key)}
              class={[
                "badge gap-1.5 py-3",
                if(@tone == row.key, do: "badge-primary", else: "badge-outline")
              ]}
            >
              <span
                class="size-2 rounded-full"
                style={"background: #{Breakdown.hue(@summary.colors, row.key)}"}
              />
              {row.label}
              <span class="font-mono tabular-nums">{delimit(row.value)}</span>
              <span class="text-xs text-muted tabular-nums">
                {percent_of(row.value, @summary.count)}
              </span>
            </button>
          </div>
        </:controls>
        <:footer>
          <div
            :if={@summary.exclusions != []}
            id="routing-summary-exclusions"
            class="flex flex-wrap gap-2 px-4 pb-3"
          >
            <span class="text-xs text-base-content/60">Top exclusions</span>
            <span
              :for={{reason, count} <- @summary.exclusions}
              class="badge badge-ghost badge-sm gap-1"
            >
              {reason}
              <span class="font-mono tabular-nums">{delimit(count)}</span>
            </span>
          </div>
        </:footer>
      </Breakdown.breakdown>
    </div>
    """
  end

  defp summarize(requests) do
    tones =
      requests
      |> Enum.frequencies_by(&RoutingVerdict.summarize(&1.routing_decision).tone)

    exclusions =
      requests
      |> Enum.flat_map(&excluded(&1.routing_decision))
      |> Enum.frequencies_by(&elem(RoutingVerdict.exclusion_parts(&1), 1))
      |> Enum.sort_by(fn {reason, count} -> {-count, reason} end)
      |> Enum.take(3)

    pairs = for tone <- RoutingVerdict.tones(), count = tones[tone], do: {tone, count}

    %{
      count: length(requests),
      rows:
        for(
          {tone, count} <- pairs,
          do: %{key: tone, label: RoutingVerdict.tone_label(tone), value: count}
        ),
      colors: Breakdown.colors(pairs),
      exclusions: exclusions
    }
  end

  defp filter_tone(requests, nil), do: requests

  defp filter_tone(requests, tone),
    do: Enum.filter(requests, &(RoutingVerdict.summarize(&1.routing_decision).tone == tone))

  defp tone_badge_class(:decided), do: "badge-success"
  defp tone_badge_class(:fallback), do: "badge-warning"
  defp tone_badge_class(:shadow), do: "badge-info"
  defp tone_badge_class(:pinned), do: "badge-ghost"
  defp tone_badge_class(_tone), do: "badge-ghost"

  defp attempt_gloss(attempt), do: RoutingVerdict.outcome_gloss(outcome(attempt))

  defp tone_icon(:decided), do: "hero-check-circle"
  defp tone_icon(:declined), do: "hero-minus-circle"
  defp tone_icon(:fallback), do: "hero-arrow-uturn-left"
  defp tone_icon(:shadow), do: "hero-eye"
  defp tone_icon(:pinned), do: "hero-link"
  defp tone_icon(_tone), do: "hero-arrow-right"

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
