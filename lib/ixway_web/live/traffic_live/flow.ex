defmodule IxwayWeb.TrafficLive.Flow do
  @moduledoc "Gateway destination layout, search, pool navigation and read-only routing graph."

  use IxwayWeb, :html

  import IxwayWeb.TrafficLive.Display

  @map_width 1120
  @map_inset 48

  attr :destinations, :list, required: true
  attr :backends, :list, required: true
  attr :focused_pool, :any, required: true
  attr :pool_page, :integer, required: true
  attr :map_page, :integer, required: true
  attr :selected, :any, required: true
  attr :filter, :string, required: true
  attr :destination_query, :string, required: true
  attr :paused, :boolean, required: true
  attr :display, :any, required: true
  attr :traffic_unavailable, :boolean, required: true
  attr :seconds, :integer, required: true
  attr :hub_rate, :any, required: true
  attr :hub_settled, :any, required: true

  @doc "Renders the current page of observed destinations and their measured traffic."
  @spec destination_map(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def destination_map(assigns) do
    focus_pool = Enum.find(assigns.destinations, &(&1.id == assigns.focused_pool))

    filtered =
      if focus_pool do
        focus_pool.members
      else
        Enum.filter(
          assigns.destinations,
          &((assigns.filter == "all" or to_string(&1.kind) == assigns.filter) and
              destination_matches?(&1, assigns.destination_query))
        )
      end

    page_size = 6
    pages = max(1, ceil(length(filtered) / page_size))
    page = min(if(focus_pool, do: assigns.pool_page, else: assigns.map_page), pages - 1)
    visible = Enum.slice(filtered, page * page_size, page_size)

    assigns =
      assigns
      |> assign(
        focus_pool: focus_pool,
        visible: visible,
        pages: pages,
        page: page,
        filtered_count: length(filtered)
      )
      |> assign_map_layout()

    ~H"""
    <section
      id="traffic-map-panel"
      class="card border border-base-300 bg-base-100 overflow-hidden"
      aria-label="Destination map"
      tabindex="-1"
      phx-keydown="overview"
      phx-key="Escape"
    >
      <header class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2 border-b border-base-300 px-4 py-2">
        <form
          :if={!@focus_pool}
          id="traffic-destination-search"
          phx-change="search"
          phx-submit="search"
          class="flex min-w-0 flex-1 flex-wrap items-center gap-x-3 gap-y-1"
        >
          <label for="traffic-destination-query" class="sr-only">Search destinations</label>
          <input
            id="traffic-destination-query"
            name="query"
            type="search"
            value={@destination_query}
            maxlength="120"
            phx-debounce="200"
            placeholder="Search destinations"
            class="input input-sm min-w-36 flex-1 sm:max-w-xs"
          />
          <span id="traffic-search-count" class="text-xs text-muted">{destination_count(
            @filtered_count,
            @destination_query
          )}<span :if={@pages > 1}> · six per page</span></span>
        </form>
        <div class="flex flex-wrap items-center gap-3">
          <button
            id="traffic-pause"
            class="btn btn-sm btn-ghost"
            phx-click="pause"
            aria-pressed={to_string(@paused)}
          >
            <.icon name={if @paused, do: "hero-play", else: "hero-pause"} class="size-4" />
            {if @paused, do: "Resume", else: "Pause"}
          </button>
          <div class="ix-window" role="group" aria-label="Destination type">
            <button
              :for={kind <- ~w(all local cloud unknown)}
              id={"traffic-filter-#{kind}"}
              phx-click="filter"
              phx-value-kind={kind}
              aria-pressed={to_string(@filter == kind)}
            >
              {String.capitalize(kind)}
            </button>
          </div>
          <div class="ix-window" role="group" aria-label="Display">
            <button
              :for={mode <- ~w(map list)}
              id={"traffic-display-#{mode}"}
              phx-click="display"
              phx-value-mode={mode}
              aria-pressed={to_string(@display == mode)}
            >
              {String.capitalize(mode)}
            </button>
          </div>
        </div>
      </header>

      <div
        :if={@focus_pool}
        id="traffic-pool-focus"
        class="flex flex-wrap items-center justify-between gap-3 border-b border-base-300 px-5 py-3"
      >
        <div class="flex min-w-0 flex-wrap items-center gap-2 text-sm">
          <button
            id="traffic-overview"
            type="button"
            phx-click={JS.push("overview") |> JS.focus(to: "#traffic-map")}
            class="btn btn-sm btn-ghost"
          >
            <.icon name="hero-arrow-left" class="size-4" /> All destinations
          </button>
          <span class="font-semibold break-words">{@focus_pool.label}</span>
          <span class="text-xs text-muted">{backend_count(length(@focus_pool.members))}</span>
        </div>
        <span id="traffic-pool-live" class="text-xs text-muted" role="status">
          {if @paused, do: "Paused", else: "Live · refreshes every second"}
        </span>
      </div>

      <div :if={@visible == []} id="traffic-empty" class="p-10">
        <.empty_state
          reason={if(@backends == [], do: :none_yet, else: :filtered)}
          title="No destinations to show"
        >
          <%= cond do %>
            <% @backends == [] -> %>
              Add a provider to give traffic a destination.
            <% @destination_query != "" and !@focus_pool -> %>
              No destinations match “{@destination_query}”.
            <% true -> %>
              No configured backends match this filter.
          <% end %>
          <:action>
            <%= cond do %>
              <% @backends == [] -> %>
                <.link
                  id="traffic-empty-add-backend"
                  navigate={~p"/fleet"}
                  class="link link-primary"
                >
                  Add a provider
                </.link>
              <% @destination_query != "" and !@focus_pool -> %>
                <button
                  id="traffic-clear-search"
                  type="button"
                  phx-click={
                    JS.push("search", value: %{query: ""}) |> JS.focus(to: "#traffic-map-panel")
                  }
                  class="link link-primary"
                >
                  Clear search
                </button>
              <% true -> %>
                <button
                  id="traffic-empty-show-all"
                  type="button"
                  phx-click="filter"
                  phx-value-kind="all"
                  class="link link-primary"
                >
                  Show all backends
                </button>
            <% end %>
          </:action>
        </.empty_state>
      </div>

      <div
        :if={@display == "map" and @visible != []}
        class="ix-traffic-viewport"
        style={"height: #{@height}px"}
      >
        <p id="traffic-map-desc" class="sr-only">
          <%= if @focus_pool do %>
            Gateway left, pool center, member backends right. Backend activity includes all routes, including other pools.
          <% else %>
            Destinations follow execution location. Select a pool to expand its backends, or a destination to inspect it.
          <% end %>
          Animated paths indicate observed in-flight or recently settled requests, not individual tokens.
        </p>
        <Hakushi.Components.canvas
          id="traffic-map"
          data-pool={@focus_pool && @focus_pool.profile}
          data-layout={@layout}
          aria-describedby="traffic-map-desc"
          graph={traffic_graph(assigns)}
          readonly={true}
          on_change={&IxwayWeb.TrafficLive.refuse_canvas_change/2}
          export={false}
          minimap={false}
          wheel={:pan}
          fit={:readable}
          refit
          background={:dots}
          label="Live inference destinations"
          class="ix-traffic-canvas"
        >
          <:node :let={canvas_node} type="destination">
            <Hakushi.Components.handle kind={:target} side={canvas_node.data.side} />
            <Hakushi.Components.handle
              :if={canvas_node.data.focused && Map.has_key?(canvas_node.data.item, :pool)}
              id="members"
              kind={:source}
              side={:right}
            />
            <svg
              width={canvas_node.width}
              height={canvas_node.height}
              viewBox={"0 #{-canvas_node.data.svg_height / 2} #{canvas_node.data.item.content_width} #{canvas_node.data.svg_height}"}
              data-hakushi-nodrag
            >
              <.map_node
                node={canvas_node.data.item}
                selected={canvas_node.data.selected}
                focused={canvas_node.data.focused}
                unavailable={canvas_node.data.unavailable}
              />
            </svg>
          </:node>
          <:node :let={canvas_node} type="gateway">
            <Hakushi.Components.handle id="local" kind={:source} side={:left} />
            <Hakushi.Components.handle id="cloud" kind={:source} side={:right} />
            <Hakushi.Components.handle id="incoming" kind={:target} side={:top} />
            <Hakushi.Components.handle id="batch" kind={:source} side={:bottom} />
            <svg
              width={canvas_node.width}
              height={canvas_node.height}
              viewBox="0 0 186 86"
              class="traffic-hub"
              data-hakushi-nodrag
            >
              <rect x="0" y="0" width="186" height="86" rx="6" />
              <IxwayWeb.Logo.flowing_mark
                id="traffic-hub-mark"
                rate={canvas_node.data.rate}
                paused={canvas_node.data.paused}
                x="70.6"
                y="10"
                width="44.8"
                height="40"
              />
              <text x="93" y="71" text-anchor="middle" class="traffic-muted">
                {count(canvas_node.data.settled)} settled · last 10s
              </text>
            </svg>
          </:node>
          <:node :let={canvas_node} type="caption">
            <Hakushi.Components.handle kind={canvas_node.data.kind} side={canvas_node.data.side} />
            <svg
              width={canvas_node.width}
              height={canvas_node.height}
              viewBox="0 0 280 64"
              class="traffic-caption-node"
              data-hakushi-nodrag
            >
              <rect x="0" y="0" width="280" height="64" rx="6" />
              <text x="140" y="22" text-anchor="middle" class="traffic-caption">
                {canvas_node.data.title}
              </text>
              <text x="140" y="44" text-anchor="middle" class="traffic-muted">
                {canvas_node.data.subtitle}
              </text>
            </svg>
          </:node>
        </Hakushi.Components.canvas>
      </div>

      <div :if={@display == "list" and @visible != []} class="ix-scroll-x overflow-x-auto">
        <.live_component
          module={IxwayWeb.DataTable}
          id="traffic-destinations"
          rows={@visible}
          paginate={false}
          row_id={& &1.id}
        >
          <:col :let={b} label="Destination" sort={:id}>
            <a
              href="#destination-detail"
              class="link link-primary"
              phx-click="select"
              phx-value-id={b.id}
            >{Map.get(b, :label, b.id)}</a>
            <div class="mt-1 flex flex-wrap items-center gap-1 text-xs text-base-content/60">
              <.route_chip side={b.kind} /> {b.engine}
            </div>
          </:col>
          <:col :let={b} label="In flight" sort={:in_flight}>
            {count(b.in_flight)}
          </:col>
          <:col :let={b} label="Waiting here" sort={:queued}>
            {count(b.queued)}
          </:col>
          <:col
            :let={b}
            label={"TTFT mean, last #{@seconds}s"}
            sort={&(&1.traffic && &1.traffic.ttft_ms)}
            field={:ttft}
          >
            {latency(b.traffic && b.traffic.ttft_ms)}
          </:col>
          <:col
            :let={b}
            label={"Settled, last #{@seconds}s"}
            sort={&(&1.traffic && &1.traffic.count)}
            field={:settled}
          >
            {if @traffic_unavailable, do: "—", else: settled_count(b.traffic)}
          </:col>
        </.live_component>
      </div>

      <nav
        :if={@pages > 1}
        aria-label="Destination pages"
        class="flex flex-wrap items-center justify-end gap-2 border-t border-base-300 px-5 py-3 text-xs text-base-content/60"
      >
        <button
          id="traffic-page-previous"
          class="btn btn-xs btn-ghost"
          phx-click="page"
          phx-value-direction="previous"
          disabled={@page == 0}
        >Previous</button>
        <span id="traffic-map-page">{@page + 1} / {@pages} · {if @focus_pool,
          do: backend_count(@filtered_count),
          else: destination_count(@filtered_count, "")}</span>
        <button
          id="traffic-page-next"
          class="btn btn-xs btn-ghost"
          phx-click="page"
          phx-value-direction="next"
          disabled={@page + 1 >= @pages}
        >Next</button>
      </nav>
    </section>
    """
  end

  defp traffic_graph(assigns) do
    nodes =
      Enum.map(assigns.nodes, fn node ->
        item =
          Map.take(
            node,
            ~w(id label engine in_flight queued resource_key content_width kind remaining quota_known quota_total)a
          )

        item =
          Map.merge(item, %{
            x: 0,
            y: 0,
            traffic: node.traffic && Map.take(node.traffic, [:count, :ttft_ms, :recent])
          })

        item = if Map.has_key?(node, :pool), do: Map.put(item, :pool, %{}), else: item

        %{
          id: "destination:" <> node.id,
          type: "destination",
          x: node.x,
          y: node.y - assigns.card_height / 2,
          width: node.width,
          height: assigns.card_height,
          data: %{
            item: item,
            svg_height: assigns.svg_height,
            selected: assigns.selected,
            focused: assigns.focus_pool != nil,
            unavailable: assigns.traffic_unavailable,
            side: if(node.x < assigns.hub_x, do: :right, else: :left)
          }
        }
      end)

    hub = %{
      id: "gateway",
      type: "gateway",
      width: round(186 * assigns.scale),
      height: round(86 * assigns.scale),
      x: assigns.hub_x - round(186 * assigns.scale) / 2,
      y: (assigns.height - round(86 * assigns.scale)) / 2,
      data: %{rate: assigns.hub_rate, paused: assigns.paused, settled: assigns.hub_settled}
    }

    edges =
      Enum.map(assigns.nodes, fn node ->
        {source, handle} = edge_source(assigns.focus_pool, node, assigns.hub_x)

        %{
          id: "traffic-edge-" <> node.id,
          source: source,
          target: "destination:" <> node.id,
          source_handle: handle,
          animated: !assigns.paused and active?(node),
          marker: "none",
          path: "bezier"
        }
      end)

    incoming = %{
      id: "incoming",
      type: "caption",
      width: round(280 * assigns.scale),
      height: round(64 * assigns.scale),
      x: assigns.hub_x - round(280 * assigns.scale) / 2,
      y: 30,
      data: %{
        kind: :source,
        side: :bottom,
        title: "INCOMING REQUESTS",
        subtitle: "Interactive · internal · batch"
      }
    }

    batch = %{
      id: "batch",
      type: "caption",
      width: round(280 * assigns.scale),
      height: round(64 * assigns.scale),
      x: assigns.hub_x - round(280 * assigns.scale) / 2,
      y: assigns.height - 30 - round(64 * assigns.scale),
      data: %{
        kind: :target,
        side: :top,
        title: "DURABLE BATCH QUEUE",
        subtitle: "Counts under Batch inference"
      }
    }

    edges =
      edges ++
        [
          %{
            id: "incoming-gateway",
            source: "incoming",
            target: "gateway",
            target_handle: "incoming",
            marker: "none",
            path: "straight"
          },
          %{
            id: "gateway-batch",
            source: "gateway",
            target: "batch",
            source_handle: "batch",
            marker: "none",
            path: "straight"
          }
        ]

    Hakushi.Graph.new(nodes: [incoming, hub, batch | nodes], edges: edges)
  end

  defp edge_source(%{id: pool}, %{id: member}, _hub_x) when member != pool,
    do: {"destination:" <> pool, "members"}

  defp edge_source(_pool, %{x: x}, hub_x) when x < hub_x, do: {"gateway", "local"}
  defp edge_source(_pool, _node, _hub_x), do: {"gateway", "cloud"}

  attr :node, :map, required: true
  attr :selected, :any, required: true
  attr :focused, :boolean, required: true
  attr :unavailable, :boolean, required: true

  defp map_node(assigns) do
    assigns =
      assigns
      |> assign(:pool?, Map.has_key?(assigns.node, :pool))
      |> assign(
        :width,
        assigns.node.content_width
      )
      |> assign(:height, if(assigns.focused, do: 76, else: 60))

    ~H"""
    <a
      id={"traffic-node-#{@node.id}"}
      href={if @pool?, do: "#", else: "#destination-detail"}
      phx-click={
        if @pool?, do: JS.push("select") |> JS.focus(to: "#traffic-map-panel"), else: "select"
      }
      phx-value-id={@node.id}
      class={["traffic-node traffic-#{@node.kind}", @focused && !@pool? && "traffic-connection"]}
      style={"transform: translate(#{@node.x}px, #{@node.y}px)"}
      data-selected={to_string(@selected == @node.id)}
      aria-label={"#{if @pool?, do: "Expand", else: "Inspect"} #{Map.get(@node, :label, @node.id)}"}
      aria-expanded={@pool? && to_string(@focused)}
      aria-controls={@pool? && "traffic-map"}
    >
      <title>
        {Map.get(@node, :label, @node.id)} · {@node.engine} · {count(@node.in_flight)} in flight · {count(
          @node.queued
        )} waiting on this node for {@node.resource_key}
      </title>
      <rect
        :if={@pool? && !@focused}
        x="8"
        y={-@height / 2 - 8}
        width={@width - 16}
        height={@height}
        rx="10"
      />
      <rect
        :if={@pool? && !@focused}
        x="4"
        y={-@height / 2 - 4}
        width={@width - 8}
        height={@height}
        rx="10"
      />
      <rect x="0" y={-@height / 2} width={@width} height={@height} rx="10" />
      <circle
        cx="16"
        cy="-17"
        r="3"
        class={if active?(@node), do: "traffic-node-lit", else: "traffic-node-idle"}
      />
      <foreignObject x="27" y="-28" width={@width - 39} height="20">
        <div xmlns="http://www.w3.org/1999/xhtml" class="flex h-full items-center gap-2">
          <span class="traffic-node-name truncate">{Map.get(@node, :label, @node.id)}</span>
          <span class="traffic-muted ml-auto shrink-0" data-activity>
            {if active?(@node), do: "Active", else: "Idle"}
          </span>
        </div>
      </foreignObject>
      <text x="13" y={if @focused, do: 10, else: 5} class="traffic-muted">
        {count(@node.in_flight)} in flight
        <tspan dx="7">{count(@node.queued)} waiting</tspan>
      </text>
      <text x="13" y={if @focused, do: 29, else: 22} class="traffic-muted">
        <%= cond do %>
          <% @pool? -> %>
            {@node.engine} · {pool_quota_label(@node)}
          <% @focused -> %>
            {if @unavailable, do: "—", else: settled_count(@node.traffic)} settled / 60s · quota {quota_used_text(
              @node.remaining
            )}
          <% true -> %>
            <tspan class="traffic-id">{@node.engine}</tspan>
            · TTFT mean {latency(@node.traffic && @node.traffic.ttft_ms)}
        <% end %>
      </text>
    </a>
    """
  end

  defp assign_map_layout(%{visible: visible, focus_pool: focus_pool} = assigns) do
    local = Enum.filter(visible, &(&1.kind == :local))
    cloud = Enum.filter(visible, &(&1.kind in [:cloud, :unknown]))

    height = if focus_pool, do: max(544, length(visible) * 96 + 112), else: 544
    rows = if focus_pool, do: length(visible), else: max(length(local), length(cloud))
    svg_height = if focus_pool, do: 90, else: 76

    # Size against the busiest column on this page. Scale the SVG viewBox as
    # a unit so the destination name, metrics and hit target all grow together.
    scale = min(1.65, (height - 2 * @map_inset) / (max(rows, 1) * (svg_height + 4)))
    card_height = round(svg_height * scale)
    layout = map_layout(focus_pool, local, cloud)
    # Keep a gutter between the enlarged hub column and the flanking nodes.
    width = max(@map_width, round(760 * scale) + 48)
    half_caption = round(280 * scale) / 2

    hub_x =
      case layout do
        :split -> width / 2
        :local -> width - half_caption
        _ -> half_caption
      end

    nodes =
      if focus_pool do
        member_x = width - round(246 * scale)
        pool_x = (2 * half_caption + member_x - round(200 * scale)) / 2

        position([focus_pool], pool_x, height, 200, scale) ++
          position(visible, member_x, height, 246, scale)
      else
        card_width = if layout == :split, do: 240, else: 280

        position(local, 0, height, card_width, scale) ++
          position(cloud, width - round(card_width * scale), height, card_width, scale)
      end

    assign(assigns,
      nodes: nodes,
      card_height: card_height,
      svg_height: svg_height,
      layout: layout,
      hub_x: hub_x,
      scale: scale,
      height: height
    )
  end

  defp position(backends, x, height, content_width, scale) do
    step = (height - 2 * @map_inset) / max(length(backends), 1)

    backends
    |> Enum.with_index()
    |> Enum.map(fn {backend, i} ->
      Map.merge(backend, %{
        x: x,
        y: @map_inset + (i + 0.5) * step,
        content_width: content_width,
        width: round(content_width * scale)
      })
    end)
  end

  defp map_layout(%{}, _local, _cloud), do: :pool
  defp map_layout(nil, [], _cloud), do: :cloud
  defp map_layout(nil, _local, []), do: :local
  defp map_layout(nil, _local, _cloud), do: :split

  defp active?(b), do: (b.in_flight || 0) > 0 or (b.traffic && b.traffic.recent) == true

  defp destination_matches?(_destination, ""), do: true

  defp destination_matches?(destination, query) do
    pool = Map.get(destination, :pool, %{})

    text = [
      destination.id,
      Map.get(destination, :label),
      Map.get(destination, :profile),
      destination.provider,
      destination.engine,
      pool["type"],
      pool["scope"],
      if(pool["scope"], do: pool_scope_label(pool["scope"]))
    ]

    text
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
    |> String.downcase()
    |> String.contains?(String.downcase(query))
  end

  defp destination_count(1, ""), do: "1 destination"
  defp destination_count(n, ""), do: "#{count(n)} destinations"
  defp destination_count(1, _query), do: "1 match"
  defp destination_count(n, _query), do: "#{count(n)} matches"

  defp backend_count(1), do: "1 backend"
  defp backend_count(n), do: "#{count(n)} backends"

  defp pool_quota_label(%{remaining: nil}), do: "Quota unknown"

  defp pool_quota_label(%{quota_known: known, quota_total: total} = pool) when known < total,
    do: "Quota " <> quota_used_text(pool.remaining) <> ", partial"

  defp pool_quota_label(pool), do: "Quota " <> quota_used_text(pool.remaining) <> ", mean"
end
