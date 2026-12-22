defmodule IxwayWeb.RequestLive.Show do
  @moduledoc """
  The request inspector: one request, everything recorded about it.

  This is where `Ixway.Observe.Replay` pays off. The ledger row carries
  usage and cost; the *content* — which blocks the model returned, how
  long each is, whether the stream terminated — only exists as captured bytes,
  and replaying them is what turns a row into something a human can read.

  Capture is on by default, but a key or project in privacy mode, the
  instance switch, the size cap and the retention window can each leave a
  request without bodies, so the page has to be useful without them. Everything except the body panels comes from the
  ledger row.

  ## Mostly static, and one panel that is not

  A settled request is immutable, so almost all of this page is correctly
  frozen at mount. The exception is everything derivation writes — the prefix
  edge, the session identity it resolves, the attribution rows it produces —
  which lands later, in an Oban job. Open a request the instant it settles and
  the prefix panel reads "Not derived yet"; before this subscription it read
  that *permanently*, because nothing ever told the page otherwise. The one
  transient state on the page was the one that never cleared.

  So: subscribe to `Ixway.Observe.Derive.topic/0`, and act only on the event
  whose `request_id` is this request's. A derivation elsewhere — including
  another request in this same session — must not touch this page.

  On a match the ledger row is **re-read** rather than patched from the
  payload. The event carries identity, not state, and at one event per page
  per lifetime the query is not worth avoiding; the list pages fold because
  they see every settlement, and this page sees one. The capture is not
  re-read: it is written at settlement and derivation does not touch it.
  """

  use IxwayWeb, :live_view

  alias IxwayWeb.CaptureComponents
  import IxwayWeb.FilterComponents, only: [scope_banner: 1]
  import IxwayWeb.RequestComponents, only: [record_row: 1, usage: 2]

  alias Ixway.Observe.{Derive, Ledger, Replay, SubscriptionValue}
  alias Ixway.Operator.Settings
  alias Ixway.Pricing.SubscriptionReference
  alias Ixway.Query.Filter
  alias Ixway.Workspace
  alias IxwayWeb.{AccessPolicy, Drill, Filters, Metric}
  alias IxwayWeb.{ProviderName, Terms, TimeText}

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    scope = socket.assigns.current_scope

    # A request that is missing and one the reader may not see take the same
    # road out, so a refusal discloses nothing.
    with %{} = request <- Ledger.get(id),
         {:ok, %{content?: content?}} <-
           AccessPolicy.admit_detail(scope, {:request, request.id}) do
      capture = if content?, do: read_capture(scope, request)

      if connected?(socket), do: Phoenix.PubSub.subscribe(Ixway.PubSub, Derive.topic())

      {:ok,
       socket
       |> assign(:page_title, "Request #{String.slice(request.id, 0, 8)}")
       |> assign(:reader, AccessPolicy.link_admission(scope))
       |> assign_request(request)
       |> assign(
         :fleet_link?,
         AccessPolicy.allowed?(IxwayWeb.FleetLive, scope) and
           not is_nil(Drill.backend_anchor(request.backend_id))
       )
       |> assign(:custody, {:request, request.id})
       |> assign(:content_disclosed?, content?)
       |> assign(:capture, capture)
       |> assign(:replayed, replay(request, capture))
       |> assign(:instance_capture?, Settings.value!("gateway.raw_capture") == true)
       |> assign(:tab, :overview)}
    else
      _ ->
        {path, message} =
          AccessPolicy.detail_refusal(__MODULE__, scope, {~p"/requests", "No such request."})

        {:ok, socket |> put_flash(:error, message) |> push_navigate(to: path)}
    end
  end

  # An org-wide reader reads the capture as they always have; anyone else
  # goes through the workspace's audited, content-gated read.
  defp read_capture(scope, request) do
    if AccessPolicy.full_dashboard?(scope),
      do: Ledger.capture(request.id),
      else: Workspace.capture(scope, request.id)
  end

  @tabs [overview: "Overview", response: "Response", routing: "Routing", raw: "Raw capture"]

  # The origin a drill arrived from, so the way back is the page the reader
  # came from rather than a hard-coded one; `nil` falls back to the ledger.
  # The tab is in the URL too, so a link, a reload or Back opens the same one.
  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> assign(:via, Drill.origin(Filters.via(params), :requests, socket.assigns.current_scope))
     |> assign(:tab, tab(params["tab"]))}
  end

  defp tabs, do: @tabs

  defp tab(value) do
    Enum.find_value(@tabs, :overview, fn {tab, _label} -> Atom.to_string(tab) == value && tab end)
  end

  # The request's own address, with its origin, on one tab. Overview is the
  # page's default and stays out of the address.
  defp tab_path(id, tab, via) do
    base = Drill.to({:request, id}, %{via: via})

    case tab do
      :overview -> base
      tab -> base <> if(String.contains?(base, "?"), do: "&", else: "?") <> "tab=#{tab}"
    end
  end

  @impl true
  def handle_info({:derived, %{request_id: announced}}, socket) do
    current = socket.assigns.request

    if announced == current.id do
      # Re-read by *our* id rather than the announced one. They are equal on
      # this branch, and keeping it that way means a filter that ever stops
      # holding shows up as a stale panel rather than as this page quietly
      # rendering somebody else's request.
      #
      # `||` keeps a row deleted since mount from blanking the page: the last
      # good render beats a crash.
      {:noreply, assign_request(socket, Ledger.get(current.id) || current)}
    else
      {:noreply, socket}
    end
  end

  # Derivation can update the record after mount. Refresh the same row shape
  # used by the list whenever the inspector receives a new record.
  # Which of the session, the extended request and a continuation's named
  # request this page links to admit the reader is re-read with the record,
  # since derivation is what gives the request a session
  # (`AccessPolicy.admitted_details/2`).
  defp assign_request(socket, request) do
    refs =
      for ref <- [
            {:session, request.derived_session_id},
            {:request, request.prefix_parent_id},
            {:request, named_parent_id(request.prefix_break_detail)}
          ],
          elem(ref, 1),
          do: ref

    assign(socket,
      request: request,
      row: record_row(request),
      admitted: AccessPolicy.admitted_details(socket.assigns.current_scope, refs)
    )
  end

  # Every drill on the page asks its target for this reader (`IxwayWeb.Drill`).
  defp links(via, reader, admitted), do: %{via: via, reader: reader, admitted: admitted}

  # Gateway › Requests when the reader may open it; otherwise the reader's
  # own requests (Personal), the only list a custody reader of this page has.
  defp session_requests_path(session_id, reader) do
    path = ~p"/requests?#{[session_id: session_id]}"
    if Drill.opens?(path, reader), do: path, else: ~p"/me/requests?#{[session_id: session_id]}"
  end

  defp backend_requests_href(request, links),
    do:
      Drill.to(
        {:requests, Filter.put(Filter.new(:requests), {:backend, :eq, request.backend_id})},
        links
      )

  defp chain_href(request, links),
    do:
      Drill.to(
        {:requests, Filter.put(Filter.new(:requests), {:chain, :eq, request.chain_id})},
        Map.put(links, :window, :all)
      )

  defp model_href(%{resolved_model: nil}, _links), do: nil

  defp model_href(%{resolved_model: model}, links),
    do:
      Drill.to(
        {:composition, Filter.put(Filter.new(:requests), {:model, :eq, model})},
        links
      )

  defp replay(_request, nil), do: nil

  defp replay(request, capture) do
    dialect = String.to_existing_atom(request.ingress_dialect || "anthropic")

    case Replay.response(capture.response_body, dialect,
           stream: request.stream,
           http_status: request.http_status
         ) do
      {:ok, response} -> response
    end
  rescue
    # An inspector that 500s on a body it cannot parse is worse than one that
    # says so: the row is still worth reading, and an unparseable capture is
    # itself a finding.
    _exception -> nil
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :instance_capture?, :boolean, required: true

  # Why a request has no stored body. The row does not record which rule
  # withheld it, so only the instance switch, read now, is named as the cause:
  # while it is off no request is captured. With it on, the request may have
  # run while it was off, so every cause stays possible.
  defp not_captured(%{instance_capture?: false} = assigns) do
    ~H"""
    <.empty_state reason={:withheld} title={@title}>
      <span id={@id}>Instance capture is off, so no request stores a body.</span>
      <:action>
        <.link id={@id <> "-setting"} navigate={CaptureComponents.setting_path()} class="link">
          Turn on body capture
        </.link>
      </:action>
    </.empty_state>
    """
  end

  defp not_captured(assigns) do
    ~H"""
    <.empty_state reason={:withheld} title={@title}>
      <span id={@id} class="inline-flex items-center gap-1">
        Not stored, or since removed by retention.
        <.info label="Why a request has no body" id={@id <> "-info"}>
          When it ran, instance or key capture was off, privacy mode applied or the body was
          over the capture limit, or retention has since removed it.
        </.info>
      </span>
    </.empty_state>
    """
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
      active={:requests}
      via={@via}
    >
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div class="min-w-0">
          <.scope_banner
            filter={Filter.new(:requests)}
            opts={[entity: :requests]}
            via={@via}
            clear={Drill.to({:request, @request.id}, %{via: @via})}
          />
          <.page_heading
            title={@request.requested_model || "Model not recorded"}
            class="mt-1"
            scope={heading_scope(@request)}
            ask={%{page: "Request", request: @request.id}}
            current_scope={@current_scope}
          >
            <:info label="About this request">
              One request through the gateway: ask, serving route, cost and capture.
            </:info>
            <:aside>
              <.status_badge
                id="request-status"
                status={@request.status}
                http_status={@request.http_status}
                error={@request.error}
              />
            </:aside>
          </.page_heading>
          <%!--
            A refusal is the gateway doing what an operator asked, so the page
            says which limit, for which key, before anything else — the stored
            status alone reads as a fault. The client's own message follows,
            since it is what the harness printed.
          --%>
          <div
            :if={IxwayWeb.RequestOutcome.refused?(@request)}
            id="request-refusal"
            class="mt-2 max-w-3xl space-y-1 text-sm"
          >
            <p class="font-medium text-warning">{IxwayWeb.RequestOutcome.explanation(@request)}</p>
            <p
              :if={IxwayWeb.RequestOutcome.client_message(@request)}
              class="text-base-content/70"
            >
              The client was told: “{IxwayWeb.RequestOutcome.client_message(@request)}”
            </p>
          </div>
        </div>

        <%!--
          The conversation this request belongs to, which is the *derived*
          session and not the header the client asserted. That page has the
          flame graph, the timeline and every request in the conversation on
          it; linking to a filtered ledger list instead sent a reader to a
          table when they asked for the conversation.

          Derivation is an Oban job that runs after settlement, so a
          freshly-settled request has no session page yet. Its requests are
          still reachable by the key it asserted — a different offer, and
          labelled as one rather than dressed up as the same button. The page
          already re-reads on `Derive.topic/0`, so this becomes the real link
          the moment derivation lands.
        --%>
        <.link
          :if={
            @request.derived_session_id &&
              Drill.to({:session, @request.derived_session_id}, links(@via, @reader, @admitted))
          }
          id="whole-session"
          navigate={
            Drill.to({:session, @request.derived_session_id}, links(@via, @reader, @admitted))
          }
          class="btn btn-sm"
        >
          <.icon name="hero-fire" class="size-4" /> Whole session
        </.link>
        <.link
          :if={is_nil(@request.derived_session_id) and @request.session_id}
          id="session-requests"
          navigate={session_requests_path(@request.session_id, @reader)}
          class="btn btn-sm"
          title="This request has not been analysed into a session yet, so it has no flame graph"
        >
          <.icon name="hero-list-bullet" class="size-4" /> Session requests
        </.link>
      </div>

      <%!--
        The route, requested to served: the model's landing is composition
        narrowed to it, the backend's is its fleet card, with the ledger
        narrowed to it beside.
      --%>
      <div id="request-route-strip" class="flex flex-wrap items-center gap-2 font-mono text-sm">
        <span id="route-requested">{@request.requested_model || "—"}</span>
        <.icon name="hero-arrow-right" class="size-4 text-base-content/50" />
        <.link
          :if={model_href(@request, links(@via, @reader, @admitted))}
          id="request-model-composition"
          navigate={model_href(@request, links(@via, @reader, @admitted))}
          class="link link-hover"
        >
          {@request.resolved_model}
        </.link>
        <span
          :if={@request.resolved_model && !model_href(@request, links(@via, @reader, @admitted))}
          id="request-model"
        >
          {@request.resolved_model}
        </span>
        <span :if={is_nil(@request.resolved_model)} id="route-unserved" class="text-base-content/60">
          not served
        </span>
        <span :if={@request.backend_id} class="text-base-content/60">on</span>
        <.link
          :if={@fleet_link?}
          id="request-backend-fleet"
          navigate={Drill.to({:backend, @request.backend_id}, %{via: @via})}
          class="link link-hover"
        >
          <ProviderName.name backend={@request.backend_id} id="request-backend-name" />
        </.link>
        <ProviderName.name
          :if={@request.backend_id && !@fleet_link?}
          backend={@request.backend_id}
          id="request-backend-name"
        />
        <.link
          :if={
            @request.backend_id && backend_requests_href(@request, links(@via, @reader, @admitted))
          }
          id="request-backend-requests"
          navigate={backend_requests_href(@request, links(@via, @reader, @admitted))}
          class="text-xs text-base-content/60 link link-hover"
        >
          every request it served
        </.link>
      </div>

      <div class="ix-stats">
        <%!-- drill: none — one request's own metrics; this page is the entity --%>
        <.token_tile
          id="request-tokens"
          icon="hero-hashtag"
          tone={:hero}
          input={@row.input_tokens}
          output={@row.output_tokens}
          cache_read={usage(@request, "cache_read_tokens")}
        />
        <%!-- drill: none — one request's own metrics; this page is the entity --%>
        <.stat label={Terms.measure(:cost)} icon="hero-banknotes" hint={@request.cost_provenance}>
          <.money compact unit amount={@request.cost_usd} unpriced={@request.unpriced} />
        </.stat>
        <.stat label={Terms.measure(:ttft)} icon="hero-bolt">
          <.duration ms={@row.ttft_ms} />
        </.stat>
        <.stat label={Terms.measure(:duration)} icon="hero-clock">
          <.duration ms={@row.duration_ms} />
        </.stat>
      </div>

      <div role="tablist" class="tabs tabs-border">
        <.link
          :for={{tab, label} <- tabs()}
          id={"tab-#{tab}"}
          role="tab"
          patch={tab_path(@request.id, tab, @via)}
          replace
          aria-selected={to_string(@tab == tab)}
          class={["tab", @tab == tab && "tab-active"]}
        >
          {label}
        </.link>
      </div>

      <div :if={@tab == :overview} id="panel-overview" class="grid items-start gap-4 xl:grid-cols-2">
        <.panel title="Routing">
          <dl class="divide-y divide-base-300 text-sm">
            <.field label="Ingress dialect">{@request.ingress_dialect}</.field>
            <.field label="Egress path">
              <span class="badge badge-ghost badge-sm">{@request.egress_path}</span>
              <.info :if={@request.egress_path == "req_llm"} label="About translation">
                Translated: the client's dialect differs from the backend's.
              </.info>
            </.field>
            <.field label="Streamed">{yes_no(@request.stream)}</.field>
            <.field label="In flight at dispatch">
              <span :if={is_nil(@request.inflight_at_dispatch)} class="text-base-content/60">
                {undispatched_reason(@request)}
              </span>
              <span :if={@request.inflight_at_dispatch}>
                {@request.inflight_at_dispatch}
                <.info label="About in-flight at dispatch">
                  Requests already running on this backend when it was sent. Read beside TTFT, it
                  shows how much waiting was queueing.
                </.info>
              </span>
            </.field>
          </dl>
        </.panel>

        <.accounting
          request={@request}
          via={@via}
          reader={@reader}
          admitted={@admitted}
          estimate={SubscriptionValue.request_estimate(@request)}
        />

        <.panel
          title="Prefix graph"
          class="xl:col-span-2"
          subtitle="Added and re-sent"
        >
          <:info label="About the prefix graph">
            What this request added to its conversation, and what it re-sent.
          </:info>
          <%!--
            Both branches carry ids: this is the one panel that flips while
            the page is open, so "derived state arrived" has to be assertable
            as an element rather than as a string somewhere in the document.
          --%>
          <div :if={is_nil(@request.derived_at)} id="prefix-underived">
            <.empty_state reason={:pending} title="Not analysed yet">
              <IxwayWeb.Labeling.notice
                reader={@reader}
                id="prefix-underived-note"
                topic={:analysis_pending}
                variant="plain"
                class="text-left"
              >
                To re-run it, choose scope “request” with this id:
                <code class="font-mono break-all">{@request.id}</code>
              </IxwayWeb.Labeling.notice>
            </.empty_state>
          </div>

          <dl :if={@request.derived_at} id="prefix-derived" class="divide-y divide-base-300 text-sm">
            <.field label={Terms.measure(:input)}>
              <.token_count count={@request.total_input_tokens} />
              <span class="ml-1 text-xs text-base-content/60">
                total input — uncached plus everything read from or written to cache
              </span>
            </.field>

            <.field label="Extends">
              <.link
                :if={
                  @request.prefix_parent_id &&
                    Drill.to({:request, @request.prefix_parent_id}, links(@via, @reader, @admitted))
                }
                navigate={
                  Drill.to({:request, @request.prefix_parent_id}, links(@via, @reader, @admitted))
                }
                class="link link-primary"
              >
                <.short_id value={@request.prefix_parent_id} length={8} />
              </.link>
              <.short_id
                :if={
                  @request.prefix_parent_id &&
                    is_nil(
                      Drill.to({:request, @request.prefix_parent_id}, links(@via, @reader, @admitted))
                    )
                }
                value={@request.prefix_parent_id}
                length={8}
              />
              <span
                :if={@request.prefix_parent_id && @request.prefix_link == "previous_response"}
                class="ml-1 text-xs text-base-content/60"
              >
                continues its stored response (named by <code>previous_response_id</code>){via_gloss(
                  @request.prefix_break_detail
                )}
                <.named_parent
                  :if={via_count(@request.prefix_break_detail) > 0}
                  id={named_parent_id(@request.prefix_break_detail)}
                  links={links(@via, @reader, @admitted)}
                />
              </span>
              <span :if={is_nil(@request.prefix_parent_id) and @request.prefix_break}>
                <span class="badge badge-warning badge-sm">{@request.prefix_break}</span>
                <span class="ml-1 text-xs text-base-content/60">
                  {break_gloss(@request.prefix_break, @request.prefix_break_detail)}
                </span>
                <.named_parent
                  id={named_parent_id(@request.prefix_break_detail)}
                  links={links(@via, @reader, @admitted)}
                />
              </span>
              <span
                :if={is_nil(@request.prefix_parent_id) and is_nil(@request.prefix_break)}
                class="text-base-content/60"
              >
                not placed: no usage to compare with the previous request, so it is left out of the
                graph.
              </span>
            </.field>

            <.field :if={@request.prefix_delta} label="New content">
              <span class="text-lg font-semibold tabular-nums">
                <.token_count count={@request.prefix_delta} />
              </span>
              <span class="ml-1 text-xs text-base-content/60">
                tokens, exact; the rest was sent earlier and is counted there
              </span>
            </.field>

            <.field :if={@request.prefix_delta && @request.total_input_tokens} label="Replay">
              <span class="tabular-nums">
                <.token_count count={@request.total_input_tokens - @request.prefix_delta} />
              </span>
              <span class="ml-1 text-xs text-base-content/60">
                tokens re-sent — billed again, counted once
              </span>
            </.field>

            <.field label="Blocks">
              {@request.block_count} read
              <span :if={@request.prefix_visible_block_count} class="text-base-content/60">
                · {@request.prefix_visible_block_count} compared
                <span class="text-xs">(thinking blocks excluded)</span>
              </span>
            </.field>
          </dl>
        </.panel>

        <.panel title="Usage" class="min-w-0">
          <:info label="About usage">
            {Terms.measure(:input)}: {Terms.measure_definition(:input)} The bar splits it into {Terms.measure(
              :uncached_input
            )}, {Terms.measure(:cache_read)} and {Terms.measure(:cache_write)}, then {Terms.measure(
              :output
            )}, which includes any
            reasoning. A cache write is kept for the lifetime listed beside it.
          </:info>
          <div :if={is_nil(@request.usage)}>
            <.empty_state reason={:withheld} title="No usage reported">
              UNPRICED, not free: a missing count is never a measured zero.
            </.empty_state>
          </div>
          <div :if={@request.usage} id="request-usage" class="space-y-3 p-4">
            <.tier_bar
              id="request-usage-tiers"
              heading={Terms.measure(:billed_tokens)}
              uncached_input={@row.uncached_input_tokens}
              cache_read={usage(@request, "cache_read_tokens")}
              cache_write={cache_write_total(@request)}
              output={@row.output_tokens}
              label="Token tiers of this request"
            />
            <dl id="request-usage-qualifiers" class="space-y-1 text-sm">
              <div class="flex justify-between gap-3">
                <dt class="text-base-content/60">{Terms.measure(:input)}</dt>
                <dd class="tabular-nums"><.token_count count={@row.input_tokens} /></dd>
              </div>
              <div
                :for={{label, count} <- cache_write_lifetimes(@request)}
                class="flex justify-between gap-3"
              >
                <dt class="text-base-content/60">{Terms.measure(:cache_write)}, {label}</dt>
                <dd class="tabular-nums"><.token_count count={count} /></dd>
              </div>
              <div class="flex justify-between gap-3">
                <dt class="text-base-content/60">
                  {Terms.measure(:output)}
                  <span :if={usage(@request, "reasoning_tokens")}>, of which reasoning</span>
                </dt>
                <dd class="tabular-nums">
                  <.token_count count={@row.output_tokens} />
                  <span
                    :if={usage(@request, "reasoning_tokens")}
                    class="text-base-content/60"
                  >
                    (<.token_count count={usage(@request, "reasoning_tokens")} />)
                  </span>
                </dd>
              </div>
            </dl>
          </div>
        </.panel>

        <.panel
          id="request-cache"
          title="Prompt cache"
          class="min-w-0"
          subtitle="Provider usage and recorded charges"
        >
          <dl class="divide-y divide-base-300 text-sm">
            <.field label="Provider outcome">
              {@request.cache_miss_class || "Not analysed yet"}
              <span
                :if={@request.cache_miss_detail && @request.cache_miss_detail["reason"]}
                class="ml-1 text-base-content/60"
              >
                · {@request.cache_miss_detail["reason"]}
              </span>
            </.field>
            <.field label="Ixway placement">
              {@request.prompt_cache_arm || "Not evaluated"}
              <span :if={@request.prompt_cache_outcome} class="ml-1 text-base-content/60">
                · {@request.prompt_cache_outcome}
              </span>
            </.field>
            <.field label="Price basis">
              <span :if={@request.cost_basis == "subscription_unallocated"}>
                Subscription usage is recorded; no per-request dollar cost is allocated.
              </span>
              <span :if={@request.cost_basis != "subscription_unallocated"}>
                {Terms.cost_basis_label(@request)} · cache charges use settled price rows
              </span>
            </.field>
          </dl>
          <div :if={cache_line_items(@request) != []} class="overflow-x-auto">
            <%!-- drill: none — these are this request's own settled line items --%>
            <table id="request-cache-charges" class="table table-sm">
              <thead>
                <tr>
                  <th>Tier</th><th class="text-right">Tokens</th><th class="text-right">Cost</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={line <- cache_line_items(@request)}>
                  <td>{Terms.usage_type_label(line["usage_type"])}</td>
                  <td class="text-right"><.token_count count={line["tokens"]} /></td>
                  <td class="text-right"><.money unit amount={line_usd(line)} /></td>
                </tr>
              </tbody>
            </table>
          </div>
          <p :if={cache_line_items(@request) == []} class="px-4 py-3 text-sm text-base-content/60">
            No priced cache line items were recorded for this request.
          </p>
        </.panel>
      </div>

      <div :if={@tab == :response} id="panel-response">
        <div :if={!@content_disclosed?} id="content-not-disclosed">
          <.empty_state reason={:withheld} title="Content not disclosed">
            Your access shows this request's metadata only.
          </.empty_state>
        </div>

        <div :if={@content_disclosed? and is_nil(@capture)} id="response-not-captured">
          <.not_captured
            id="response-capture-absence"
            title="Nothing to replay"
            instance_capture?={@instance_capture?}
          />
        </div>

        <div :if={(@content_disclosed? and @capture) && is_nil(@replayed)} id="response-unreadable">
          <.empty_state reason={:withheld} title="Response could not be replayed">
            Raw capture shows the stored bytes.
          </.empty_state>
        </div>

        <div :if={@replayed} class="space-y-4">
          <.panel
            title="Reassembled response"
            subtitle={"#{length(@replayed.blocks)} block(s) · #{@replayed.stop_reason || "no stop reason"}"}
          >
            <:actions>
              <span
                :if={@replayed.interrupted}
                class="badge badge-warning badge-sm"
                title="No message_stop — the client aborted or the upstream dropped"
              >
                interrupted
              </span>
              <span :if={@replayed.model} class="badge badge-ghost badge-sm font-mono">
                {@replayed.model}
              </span>
            </:actions>

            <div :if={@replayed.blocks == []}>
              <.empty_state reason={:none} title="No content blocks" />
            </div>

            <div :if={@replayed.blocks != []} class="divide-y divide-base-300">
              <div :for={{block, index} <- Enum.with_index(@replayed.blocks)} class="p-4">
                <div class="mb-2 flex items-center gap-2">
                  <span class="badge badge-ghost badge-sm font-mono">
                    #{index} {block["type"]}
                  </span>
                  <span :if={block["name"]} class="badge badge-primary badge-sm">
                    {block["name"]}
                  </span>
                  <span class="text-xs text-base-content/60">
                    {block_length(block)} chars
                  </span>
                </div>
                <pre
                  tabindex="0"
                  role="group"
                  aria-label={"Response block #{index} contents"}
                  class="max-h-80 overflow-auto rounded-box bg-base-200 p-3 text-xs whitespace-pre-wrap break-words"
                  phx-no-curly-interpolation
                ><%= block_text(block) %></pre>
              </div>
            </div>
          </.panel>
        </div>
      </div>

      <div :if={@tab == :routing} id="panel-routing">
        <.panel title="Routing decision" subtitle="Routing reason">
          <:actions>
            <.link
              :if={routing_profile(@request.routing_decision)}
              id="routing-decision-profile"
              navigate={
                ~p"/routing?#{[profile: routing_profile(@request.routing_decision), via: "requests"]}"
              }
              class="btn btn-ghost btn-xs"
            >
              Decisions from this routing profile
            </.link>
          </:actions>
          <div :if={is_nil(@request.routing_decision)}>
            <.empty_state reason={:none} title="No routing decision recorded" />
          </div>
          <div :if={@request.routing_decision}>
            <dl id="routing-decision-fields" class="divide-y divide-base-300 text-sm">
              <.field
                :for={{label, value} <- IxwayWeb.RoutingVerdict.fields(@request.routing_decision)}
                label={label}
              >
                {value}
              </.field>
            </dl>
            <div id="routing-decision-details" class="space-y-4 border-t border-base-300 p-4 text-sm">
              <section :if={routing_items(@request.routing_decision, "attempts") != []}>
                <h3 class="mb-2 font-semibold">Attempts, in order</h3>
                <ol class="space-y-2">
                  <li
                    :for={
                      {attempt, index} <-
                        Enum.with_index(routing_items(@request.routing_decision, "attempts"), 1)
                    }
                    class="flex flex-wrap items-center gap-2"
                  >
                    <span class="w-5 text-right font-mono text-xs text-base-content/60">{index}</span>
                    <span class="font-mono">{routing_target(attempt["target"])}</span>
                    <span class="badge badge-ghost badge-sm">
                      {IxwayWeb.RoutingVerdict.outcome_label(routing_outcome(attempt))}
                    </span>
                    <span class="text-base-content/60">
                      {IxwayWeb.RoutingVerdict.outcome_gloss(routing_outcome(attempt))}
                    </span>
                  </li>
                </ol>
              </section>

              <section :if={routing_items(@request.routing_decision, "candidates") != []}>
                <h3 class="mb-2 font-semibold">
                  {if get_in(@request.routing_decision, ["feature_values", "conditional_fallbacks"]),
                    do: "Eligible models (fallbacks are conditional)",
                    else: "Eligible candidates, in dispatch order"}
                </h3>
                <ol class="flex flex-wrap gap-2">
                  <li
                    :for={
                      {candidate, index} <-
                        Enum.with_index(routing_items(@request.routing_decision, "candidates"), 1)
                    }
                    class="flex items-center gap-1"
                  >
                    <span class="text-xs text-base-content/60">{index}.</span>
                    <span class={[
                      "badge badge-sm font-mono",
                      candidate == @request.routing_decision["selected"] && "badge-primary",
                      candidate != @request.routing_decision["selected"] && "badge-ghost"
                    ]}>
                      {routing_target(candidate)}
                    </span>
                    <span
                      :if={
                        IxwayWeb.RoutingVerdict.fallback_role(@request.routing_decision, candidate)
                      }
                      class="text-xs text-muted"
                    >
                      {IxwayWeb.RoutingVerdict.fallback_role(@request.routing_decision, candidate)}
                    </span>
                  </li>
                </ol>
              </section>

              <section :if={routing_items(@request.routing_decision, "excluded") != []}>
                <h3 class="mb-2 font-semibold">Excluded before ranking</h3>
                <ul class="space-y-1">
                  <li :for={exclusion <- routing_items(@request.routing_decision, "excluded")}>
                    {IxwayWeb.RoutingVerdict.exclusion_label(exclusion)}
                  </li>
                </ul>
              </section>
            </div>
            <details id="routing-decision-raw" class="border-t border-base-300 px-4 py-3">
              <summary class="cursor-pointer text-sm font-medium">Raw decision</summary>
              <p class="mt-2 text-xs text-base-content/60">
                As stored: candidate states, attempts and the strategy's replay.
              </p>
              <pre
                tabindex="0"
                role="group"
                aria-label="Raw routing decision"
                class="mt-2 max-h-[36rem] overflow-auto rounded-box bg-base-200 p-3 text-xs"
                phx-no-curly-interpolation
              ><%= Jason.encode_to_iodata!(@request.routing_decision, pretty: true) %></pre>
            </details>
          </div>
        </.panel>
      </div>

      <div :if={@tab == :raw} id="panel-raw" class="space-y-4">
        <div :if={!@content_disclosed?} id="raw-content-not-disclosed">
          <.empty_state reason={:withheld} title="Content not disclosed">
            Your access shows this request's metadata only.
          </.empty_state>
        </div>

        <div :if={@content_disclosed? and is_nil(@capture)} id="raw-not-captured">
          <.not_captured
            id="raw-capture-absence"
            title="No raw capture for this request"
            instance_capture?={@instance_capture?}
          />
        </div>

        <div :if={@capture} class="space-y-4">
          <.panel title="Request headers" subtitle="Credential values are stored as fingerprints">
            <pre
              tabindex="0"
              role="group"
              aria-label="Captured request headers"
              class="max-h-64 overflow-auto p-4 text-xs"
              phx-no-curly-interpolation
            ><%= Jason.encode_to_iodata!(@capture.request_headers, pretty: true) %></pre>
          </.panel>

          <.panel title="Request body" subtitle={byte_label(@capture.request_body)}>
            <pre
              tabindex="0"
              role="group"
              aria-label="Captured request body"
              class="max-h-[36rem] overflow-auto p-4 text-xs whitespace-pre-wrap break-words"
              phx-no-curly-interpolation
            ><%= pretty(@capture.request_body) %></pre>
          </.panel>

          <.panel title="Response body" subtitle={byte_label(@capture.response_body)}>
            <pre
              tabindex="0"
              role="group"
              aria-label="Captured response body"
              class="max-h-[36rem] overflow-auto p-4 text-xs whitespace-pre-wrap break-words"
              phx-no-curly-interpolation
            ><%= @capture.response_body %></pre>
          </.panel>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp accounting(assigns) do
    ~H"""
    <.panel title="Accounting">
      <dl class="divide-y divide-base-300 text-sm">
        <.field label="Cost">
          <.money unit amount={@request.cost_usd} unpriced={@request.unpriced} />
          <%!-- ADR-0300: an amount the pricing policy supplied, not a declared price. --%>
          <span
            :if={@request.cost_basis == "estimated_api_equivalent"}
            id="request-cost-estimated"
            class="ml-1 text-xs text-warning"
          >
            estimated · not billed
          </span>
          <span
            :if={@request.cost_basis == "policy_zero"}
            id="request-cost-policy"
            class="ml-1 text-xs text-base-content/60"
          >
            by pricing policy, no price declared
          </span>
          <span :if={partial_floor(@request)} id="request-cost-floor" class="ml-1 text-xs">
            ≥ <.money unit amount={partial_floor(@request)} />
            · partial — {unmetered_text(@request)} not metered
          </span>
        </.field>
        <.field label="Provenance">{@request.cost_provenance || "—"}</.field>
        <.field label="Basis">
          <span
            id="request-cost-basis"
            title={
              @request.cost_basis || @request.cost_provenance || (@request.unpriced && "unpriced")
            }
          >
            {Terms.cost_basis_label(@request)}
          </span>
          <span
            :if={@request.cost_basis == "catalog_mode_unpriced"}
            id="request-cost-mode"
            class="ml-1 text-xs text-base-content/60"
          >
            · {(@request.cost_breakdown || %{})["reason"]}
          </span>
          <span
            :if={(@request.cost_breakdown || %{})["reason"] == "no_api_equivalent"}
            id="request-cost-no-api-equivalent"
            class="ml-1 text-xs text-base-content/60"
          >
            · no API catalogue rate to estimate from
          </span>
        </.field>
        <.field
          :if={@request.cost_basis == "subscription_unallocated"}
          label={Terms.measure(:api_equivalent)}
        >
          <.money unit estimated amount={@estimate && @estimate.cost_usd} />
          <.basis_marker kind={:estimated} label={Terms.measure(:api_equivalent)} />
          <span class="ml-1 text-xs text-base-content/60">
            installed API catalog token rates · excludes API tool/storage fees · not billed spend or a saving
          </span>
          <span
            :if={@estimate && @estimate.reference_provider}
            class="ml-1 text-xs text-base-content/60"
          >
            · {@estimate.reference_provider} API
          </span>
          <span
            :if={@estimate && @estimate.reference_error}
            class="ml-1 text-xs text-warning"
          >
            · {SubscriptionReference.error_label(@estimate.reference_error)}
          </span>
          <span :if={is_nil(@estimate)} class="ml-1 text-xs text-warning">
            · Incomplete or interrupted usage
          </span>
        </.field>
        <.field label="Baseline model">{@request.baseline_model || "—"}</.field>
        <.field label="Baseline basis">
          <span id="request-baseline-basis">{baseline_basis(@request.counterfactual)}</span>
        </.field>
        <.field label="Baseline cost">
          <.money unit amount={@request.baseline_cost_usd} />
          <.basis_marker :if={@request.baseline_cost_usd} kind={:measured} />
        </.field>
        <.field label={Terms.measure(:saved)}>
          <.money unit amount={@request.saving_usd} />
          <.basis_marker :if={@request.saving_usd} kind={:measured} />
        </.field>
        <.field label="Input includes cached">
          {@request.input_includes_cached}
          <.info label="About cached input">
            Whether the provider's input count already includes cached tokens. Anthropic's
            does not; OpenAI's does.
          </.info>
        </.field>
        <.field label="Chain position">
          <.link
            :if={@request.chain_id && chain_href(@request, links(@via, @reader, @admitted))}
            id="request-chain-requests"
            navigate={chain_href(@request, links(@via, @reader, @admitted))}
            title="The rest of this ledger chain"
            class="link link-hover"
          >
            {@request.chain_id}
          </.link>
          <span :if={
            @request.chain_id && is_nil(chain_href(@request, links(@via, @reader, @admitted)))
          }>
            {@request.chain_id}
          </span>
          <span :if={is_nil(@request.chain_id)}>—</span>
          · #{@request.chain_seq}
        </.field>
      </dl>
      <details
        :if={@estimate && @estimate.cost_usd}
        id="request-subscription-rates"
        class="px-4 pb-4 text-xs"
      >
        <summary class="cursor-pointer">API-equivalent token rates and tiers</summary>
        <div :for={line <- @estimate.line_items}>
          {Terms.usage_type_label(line.usage_type)}: {delimit(line.tokens)} × {Metric.rate(
            line.usd_per_million
          )} =
          <.money
            unit
            amount={line.usd}
          />
          <span class="break-all text-base-content/60">· catalog source {line.row_id}</span>
        </div>
      </details>
    </.panel>
    """
  end

  defp routing_profile(%{"intent" => intent}) when is_binary(intent), do: intent
  defp routing_profile(_decision), do: nil

  defp routing_items(decision, key) do
    case decision[key] do
      items when is_list(items) -> items
      _other -> []
    end
  end

  defp routing_target(target),
    do: IxwayWeb.RoutingVerdict.target_label(target) || "Unknown target"

  defp routing_outcome(%{"outcome" => %{"kind" => _kind} = outcome}), do: outcome
  defp routing_outcome(%{"outcome" => kind}) when is_binary(kind), do: %{"kind" => kind}
  defp routing_outcome(_attempt), do: %{"kind" => "unrecorded"}

  # What the baseline was priced against (ADR-0270). A row from before the
  # basis was recorded priced at the declared baseline, or at an approved
  # agreement's (methodology 2).
  defp baseline_basis(nil), do: "—"

  defp baseline_basis(%{"inputs" => %{"baseline_basis" => basis} = inputs}),
    do: basis_text(basis) <> basis_reason(inputs)

  defp baseline_basis(%{"methodology_version" => 2}), do: "The approved agreement's baseline"
  defp baseline_basis(_counterfactual), do: basis_text("declared_override")

  defp basis_text("requested"), do: "The model it asked for"
  defp basis_text("declared_fallback"), do: "The declared baseline, as a fallback"
  defp basis_text(_declared), do: "The declared baseline"

  defp basis_reason(%{"fallback_reason" => reason}), do: " · " <> basis_reason_text(reason)
  defp basis_reason(%{"unpriced_reason" => reason}), do: " · " <> basis_reason_text(reason)
  defp basis_reason(_inputs), do: ""

  defp basis_reason_text("routing_profile"), do: "it named a routing profile"
  defp basis_reason_text("alias"), do: "it named an alias"
  defp basis_reason_text("unpriced_model"), do: "its model has no price"
  defp basis_reason_text("served_as_requested"), do: "served as asked, no price"
  defp basis_reason_text("no_model"), do: "it named no model"
  defp basis_reason_text(other), do: other

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp field(assigns) do
    ~H"""
    <div class="flex gap-4 px-4 py-2">
      <dt class="w-44 shrink-0 text-base-content/60">{@label}</dt>
      <dd class="min-w-0 flex-1 break-words">{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  # Why a request has no in-flight reading: refused by policy before dispatch,
  # served without one (recorded before the reading existed, or answered from
  # cache), or stopped short of a backend.
  defp undispatched_reason(request) do
    cond do
      IxwayWeb.RequestOutcome.refused?(request) ->
        "not recorded — refused by this gateway before dispatch"

      request.status == "ok" ->
        "not recorded"

      true ->
        "not recorded — the request never reached dispatch"
    end
  end

  # ADR-0277: a floor, never a total; the receipt says the same.
  defp partial_floor(%{cost_basis: "catalog_partial", cost_breakdown: %{"priced_usd" => floor}})
       when is_binary(floor) do
    case Decimal.parse(floor) do
      {amount, ""} -> amount
      _unparsed -> nil
    end
  end

  defp partial_floor(_request), do: nil

  defp unmetered_text(%{cost_breakdown: %{"unmetered" => [_ | _] = fees}}),
    do: Enum.map_join(fees, ", ", &(String.replace(&1, "_", " ") <> " fee"))

  defp unmetered_text(_request), do: "a fee"

  @cache_write_lifetimes [
    {"5 min", "cache_write_5m_tokens"},
    {"1 hour", "cache_write_1h_tokens"},
    {"model default lifetime", "cache_write_tokens"}
  ]

  # The lifetimes the provider reported cache writes for; none reported is
  # an empty list, never a row of zeros.
  defp cache_write_lifetimes(request) do
    for {label, key} <- @cache_write_lifetimes,
        count = usage(request, key),
        do: {label, count}
  end

  # Every cache write across lifetimes; nil when no lifetime was reported.
  defp cache_write_total(request) do
    case cache_write_lifetimes(request) do
      [] -> nil
      lifetimes -> lifetimes |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    end
  end

  defp yes_no(true), do: "Yes"
  defp yes_no(false), do: "No"
  defp yes_no(_unknown), do: "—"

  defp cache_line_items(request) do
    Enum.filter(request.cost_line_items || [], fn line ->
      String.starts_with?(line["usage_type"] || "", "cache_")
    end)
  end

  defp line_usd(%{"usd" => usd}) when is_binary(usd), do: Decimal.new(usd)
  defp line_usd(_line), do: nil

  # A request that resends its history with earlier replies as references
  # to their stored ids is diagnosed against the request that produced the
  # item it referenced last, which also carries its session.
  defp break_gloss(_break, %{"item_reference" => "agent_differs"}),
    do:
      "references a stored output item (item_reference) of another agent's request: " <>
        "it joins that conversation's session, not its turn"

  defp break_gloss(break, %{"item_reference" => "bridged"}),
    do:
      break_gloss(break) <>
        "; it references a stored output item (item_reference) of the named request, " <>
        "whose session and thread it continues"

  # A Responses continuation names the request it continues. When that
  # request could not be its parent, the diagnosed break describes the
  # content path, which a stored-state child never matches: say what the
  # named parent was instead of "first request of this conversation".
  defp break_gloss(_break, %{"previous_response" => "unresolved"}),
    do:
      "continues a stored response (previous_response_id) that Ixway has no earlier " <>
        "request for on this key (another key's response, one never relayed or since " <>
        "pruned, or one written after this request was analysed)"

  defp break_gloss(_break, %{
         "previous_response" => "negative_delta",
         "previous_response_walk" => "cache_short"
       }),
       do:
         "continues the stored response of the named request (previous_response_id), " <>
           "but is not measured against it: its prompt is smaller, and an earlier request " <>
           "in that chain fits by size but this one read little of it from cache " <>
           "(truncation, compaction, or a cache that was cold or not reported), so the " <>
           "whole prompt is charged across the history"

  defp break_gloss(_break, %{"previous_response" => why}) when is_binary(why),
    do:
      "continues the stored response of the named request (previous_response_id), " <>
        "but is not measured against it: " <> named_reason(why)

  defp break_gloss(break, _detail), do: break_gloss(break)

  defp named_reason("model_differs"), do: "it ran on a different model"

  defp named_reason("negative_delta"),
    do:
      "its prompt is smaller than that request's (for example reasoning dropped at a new " <>
        "user turn, compaction or truncation)"

  defp named_reason("no_usage"), do: "that request reported no usage"
  defp named_reason("compaction"), do: "it replaced the history with a summary"

  defp named_reason("agent_differs"),
    do:
      "that request belongs to another agent: this one joins its session as a subagent, " <>
        "not its turn"

  defp named_reason(other), do: other

  defp named_parent_id(%{"previous_response_parent_id" => id}) when is_binary(id), do: id
  defp named_parent_id(%{"item_reference_parent_id" => id}) when is_binary(id), do: id
  defp named_parent_id(_detail), do: nil

  # Requests between a continuation and the ancestor it was measured
  # against, the named one included.
  defp via_count(%{"previous_response_via" => via}) when is_list(via), do: length(via)
  defp via_count(_detail), do: 0

  defp via_gloss(detail) do
    case via_count(detail) do
      0 ->
        ""

      count ->
        "; measured against an earlier request in that chain, because the named " <>
          "request's prompt is larger than this one's (" <>
          "#{count} #{if count == 1, do: "request", else: "requests"} in between)"
    end
  end

  attr :id, :string, default: nil
  attr :links, :any, required: true

  defp named_parent(%{id: nil} = assigns), do: ~H""

  defp named_parent(assigns) do
    assigns = assign(assigns, :to, Drill.to({:request, assigns.id}, assigns.links))

    ~H"""
    <span class="ml-1 text-xs text-base-content/60">
      named request
      <.link :if={@to} navigate={@to} class="link link-primary">
        <.short_id value={@id} length={8} />
      </.link>
      <.short_id :if={is_nil(@to)} value={@id} length={8} />
    </span>
    """
  end

  defp break_gloss("compaction"), do: "the client summarized and restarted its context"

  defp break_gloss("model_switch"),
    do: "token counts are not comparable across tokenizer families"

  defp break_gloss("tools_change"), do: "the toolset changed, so the prompt prefix moved"
  defp break_gloss("system_change"), do: "the system prompt changed"
  defp break_gloss("root"), do: "first request of this conversation"
  defp break_gloss(other), do: other

  defp block_text(%{"text" => text}) when is_binary(text) and text != "", do: text

  defp block_text(%{"thinking" => thinking} = block) when is_binary(thinking) do
    if thinking == "" do
      "(thinking text omitted by the client's output config — " <>
        "the tokens were still billed; see the reasoning count above)" <>
        signature_note(block)
    else
      thinking
    end
  end

  defp block_text(%{"input" => input}) when is_map(input),
    do: Jason.encode!(input, pretty: true)

  defp block_text(block), do: Jason.encode!(block, pretty: true)

  defp signature_note(%{"signature" => signature}) when is_binary(signature) and signature != "",
    do: "\n\nSignature present (#{byte_size(signature)} bytes)."

  defp signature_note(_block), do: ""

  defp block_length(block), do: block |> block_text() |> String.length() |> delimit()

  defp byte_label(nil), do: Metric.bytes(nil)
  defp byte_label(body), do: Metric.bytes(byte_size(body))

  defp pretty(nil), do: ""

  defp pretty(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> Jason.encode!(decoded, pretty: true)
      _undecodable -> body
    end
  end

  # The request's own instant, in the reader's zone, and its short id.
  defp heading_scope(request) do
    parts = [TimeText.display(request.requested_at, :second), String.slice(request.id, 0, 8)]

    parts
    |> Enum.map(&(&1 |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()))
    |> Enum.intersperse(" · ")
    |> then(&{:safe, &1})
  end
end
