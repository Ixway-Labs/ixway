defmodule IxwayWeb.SessionLive.Show.Breakdowns do
  @moduledoc "Conversation and composition views, invocation attribution and ranked frames and requests."

  use IxwayWeb, :html

  import IxwayWeb.FlameGraph

  import IxwayWeb.SessionLive.Show.Calls, only: [kind_label: 1]
  import IxwayWeb.SessionLive.Show.Clock, only: [bar_stamp: 2]
  import IxwayWeb.SessionLive.Show.Links, only: [session_window: 1]

  alias Ixway.Query.Filter

  alias IxwayWeb.{Breakdown, Drill, ExploreLink, FlameGraph, Labeling, Terms}

  # Where a tree node opens, beyond the zoom: a turn is a row on this
  # session's timeline; a block, a message or an agent has no page of its
  # own (ADR-0064's entities-without-a-page), so nowhere.
  defp frame_href(%{ref_kind: "turn", ref_id: turn_id}, session_id, via),
    do: Drill.to({:session, session_id, turn: turn_id}, %{via: via})

  defp frame_href(_node, _session_id, _via), do: nil

  # The billed graph's frames: one per request, and only those have a page.
  @doc "Links a billed request frame to its detail page when it has an id."
  @spec request_frame_href(frame :: map(), via :: atom()) :: String.t() | nil
  def request_frame_href(%{ref_kind: "request", ref_id: id}, via),
    do: Drill.to({:request, id}, %{via: via})

  def request_frame_href(_frame, _via), do: nil

  # A bar's generating time is derived rather than stored, and a bar with no
  # first byte has none of it — which the table sorts last rather than
  # calling zero.
  defp generating_ms(bar), do: bar.ttft_ms && bar.ms && max(bar.ms - bar.ttft_ms, 0)

  # How many rows a bucket shows before eliding — with the elision said out
  # loud, never silent. Rows are `Composition.group_children/1`'s: a bucket
  # with twenty MCP servers connected spends its ten on servers rather than
  # on ten arbitrary tools from one of them.
  @bucket_children_shown 10

  defp shown_children(bucket), do: Enum.take(bucket.groups, @bucket_children_shown)

  defp elided_children(bucket) do
    case Enum.drop(bucket.groups, @bucket_children_shown) do
      [] -> nil
      rest -> %{count: length(rest), tokens: rest |> Enum.map(& &1.tokens) |> Enum.sum()}
    end
  end

  # A DOM id from a name that is not constrained to be one.
  @doc "Normalizes a display name for inclusion in an element id."
  @spec dom_key(key :: String.t()) :: String.t()
  def dom_key(key), do: String.replace(key, ~r/[^A-Za-z0-9_-]/, "-")

  attr :attributed_tokens, :integer, required: true
  attr :display_total, :integer, required: true
  attr :frames, :list, required: true
  attr :overview, :list, required: true
  attr :hidden_frames, :integer, required: true
  attr :window, :any, required: true
  attr :trail, :list, required: true
  attr :root_key, :string, required: true
  attr :include_unplaced?, :boolean, required: true
  attr :any_filter?, :boolean, required: true
  attr :in_flight, :integer, required: true
  attr :session_id, :string, required: true

  @doc "Shows the scoped token tree and separates attribution gaps from provider usage."
  @spec conversation_tree(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def conversation_tree(assigns) do
    ~H"""
    <div :if={@attributed_tokens == 0} id="tree-empty">
      <.empty_state
        reason={if(@any_filter?, do: :filtered, else: :pending)}
        title={if @any_filter?, do: "No matching attribution", else: "No tree yet"}
      >
        <p :if={not @any_filter?}>
          It appears seconds after each request is analysed; if it stays empty,
          <.link
            id="tree-empty-reanalyse"
            navigate={Labeling.operation_path(:reingest)}
            class="link link-primary"
          >re-run analysis</.link>
          for session <code class="font-mono break-all">{@session_id}</code>.
        </p>
      </.empty_state>
    </div>

    <.panel
      :if={@attributed_tokens > 0}
      id="conversation-tree"
      title="Conversation tree"
      subtitle={
        if @include_unplaced?,
          do: "Placed and unplaced attribution",
          else: "Placed attribution only"
      }
    >
      <:actions>
        <span class="hidden text-xs text-base-content/60 sm:inline">
          {length(@frames)} frames
        </span>
        <span
          :if={@in_flight > 0}
          id="frames-in-flight"
          class="badge badge-info badge-soft badge-sm gap-1"
          title="Running now — a request joins the tree once it finishes and has been analysed"
        >
          <span class="loading loading-spinner loading-xs"></span>
          {@in_flight} in flight
        </span>
        <span
          :if={@hidden_frames > 0}
          id="frames-hidden"
          class="badge badge-ghost badge-sm"
          title="Thinner than their own border at this zoom. Zoom into a parent to see them."
        >
          +{@hidden_frames} too small
        </span>
      </:actions>

      <%!--
    The trail replaces what used to be a lone "whole session" button. A
    flame graph re-roots on click, so the only way back was all the way
    out; the crumb for each ancestor is the affordance that was missing.
    --%>
      <div
        :if={@display_total > 0 and length(@overview) > 1}
        class="flex items-center gap-3 border-b border-base-300 px-4 py-2"
      >
        <span class="shrink-0 text-xs text-base-content/60">Range</span>
        <.flame_range
          id="flame-range"
          frames={@overview}
          from={elem(@window, 0)}
          to={elem(@window, 1)}
          class="grow"
        />
        <button
          :if={FlameGraph.zoomed?(@window)}
          id="range-fit"
          type="button"
          phx-click="fit"
          aria-label={"Show the whole range (now zoomed #{FlameGraph.magnification(@window)}×)"}
          title="Show the whole range"
          class="btn btn-ghost btn-xs shrink-0"
        >
          <.icon name="hero-arrows-pointing-out" class="size-3.5" /> Show all
          <span class="text-base-content/60">{FlameGraph.magnification(@window)}×</span>
        </button>
      </div>

      <nav
        :if={@trail != []}
        id="flame-trail"
        aria-label="Zoom trail"
        class="flex flex-wrap items-center gap-0.5 border-b border-base-300 px-3 py-1.5"
      >
        <%= for {crumb, index} <- Enum.with_index(@trail) do %>
          <.icon
            :if={index > 0}
            name="hero-chevron-right"
            class="size-3 shrink-0 text-base-content/30"
          />
          <span
            :if={crumb.sort_key == @root_key}
            class="px-2 py-0.5 text-xs font-medium"
            aria-current="location"
          >
            {crumb.name}
          </span>
          <button
            :if={crumb.sort_key != @root_key}
            id={if crumb.sort_key == "0000", do: "zoom-out"}
            phx-click="zoom"
            phx-value-key={crumb.sort_key}
            class="btn btn-ghost btn-xs font-normal"
          >
            {crumb.name}
          </button>
        <% end %>
      </nav>

      <p id="tree-denominator" class="px-4 py-2 text-xs text-muted">
        Display total: {delimit(@display_total)} attributed tokens
        · percentages are of the displayed subtree.
        Billing totals are unchanged.
      </p>
      <div :if={@display_total > 0} class="px-3 py-3">
        <.flame_graph id="flame-graph" frames={@frames} in_flight={@in_flight} />
      </div>
      <p
        :if={@display_total == 0}
        id="tree-unplaced-only"
        class="px-4 py-4 text-sm text-muted"
      >
        No tokens placed in this subtree. Include unplaced tokens or zoom out to inspect attribution.
      </p>

      <div class="flex flex-wrap items-center gap-x-4 gap-y-1.5 border-t border-base-300 px-4 py-2 text-xs">
        <span :for={{kind, label} <- FlameGraph.legend()} class="flex items-center gap-1.5">
          <.legend_swatch kind={kind} />
          {label}
        </span>
        <span :if={@include_unplaced?} class="flex items-center gap-1.5">
          <.legend_swatch kind="overhead" /> unplaced attribution
        </span>
        <span class="flex items-center gap-1.5 text-base-content/60">
          <span class="inline-block size-3 rounded-[3px] border-[1.5px] border-dashed border-base-content/60 bg-base-200"></span>
          mostly estimated, or nothing attributed
        </span>
      </div>
    </.panel>
    """
  end

  attr :composition, :map, required: true
  attr :rows, :list, required: true
  attr :colors, :map, required: true
  attr :billed_input, :any, required: true
  attr :any_filter?, :boolean, required: true
  attr :expanded_buckets, :any, required: true
  attr :expanded_groups, :any, required: true
  attr :session, :map, required: true
  attr :via, :any, required: true

  @doc "Groups input by source and names the rows omitted from long groups."
  @spec composition_panel(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def composition_panel(assigns) do
    ~H"""
    <Breakdown.breakdown
      id="session-composition-bd"
      panel_id="session-composition-panel"
      title="Composition"
      subtitle="Analysed token breakdown"
      rows={@rows}
      colors={@colors}
      unit={:tokens}
      total={@composition.total}
      caption="tokens"
      heading="Bucket"
      measure="Tokens"
      empty_reason={:pending}
      empty_title="No breakdown yet"
    >
      <:info>
        A row with a chevron opens into its named components. A dashed slice is mostly estimated.
      </:info>
      <%!--
        Said rather than vanished: an absent panel cannot tell "nothing
        was sent" from "nothing has been analysed yet", and the second one
        resolves by itself.
      --%>
      <:empty>
        <p
          id="session-composition-empty"
          class="px-4 py-3 text-sm text-base-content/60"
        >
          <span :if={not @any_filter?}>
            No breakdown yet. Completed requests are usually analysed within seconds.
          </span>
          <span :if={@any_filter?}>
            None of the matching requests has analysed content to break down.
          </span>
        </p>
      </:empty>
      <:controls>
        <div
          :if={@composition.total > 0}
          id="session-composition-budget"
          class="border-b border-base-300 px-4 py-2 text-xs text-base-content/60"
        >
          {delimit(@composition.total)} tokens of analysed content
          <span :if={not @any_filter?}>
            · billed input {delimit(@billed_input)} · input and output attribution,
            replay diagnostics on <.link navigate={~p"/waste"} class="link">/waste</.link>
          </span>
          <span :if={@any_filter?}>· matching requests only</span>
        </div>
      </:controls>
      <:table>
        <div :if={@composition.total > 0} class="ix-scroll-x overflow-x-auto">
          <%!-- sort: none — each expandable bucket must precede its groups and their tool rows --%>
          <table id="session-composition" class="table table-sm">
            <thead>
              <tr>
                <th>Bucket</th>
                <th class="text-right">Tokens</th>
                <th class="text-right">Share</th>
                <th class="text-right" title="Share of tokens measured exactly">Exact</th>
              </tr>
            </thead>
            <tbody>
              <%= for bucket <- @composition.buckets do %>
                <%!--
                The row opens through a real button, the way a tool call
                opens below: a `phx-click` on a `<tr>` is unreachable by
                keyboard and says nothing to a screen reader about being
                open or shut.
              --%>
                <tr id={"session-composition-#{bucket.key}"} class="hover:bg-base-200/50">
                  <td class="font-medium">
                    <button
                      :if={bucket.children != []}
                      id={"session-composition-toggle-#{bucket.key}"}
                      type="button"
                      phx-click="composition_bucket"
                      phx-value-bucket={bucket.key}
                      aria-expanded={to_string(MapSet.member?(@expanded_buckets, bucket.key))}
                      class="flex items-center gap-1.5 text-left hover:text-base-content"
                    >
                      <.icon
                        name={
                          if MapSet.member?(@expanded_buckets, bucket.key),
                            do: "hero-chevron-down",
                            else: "hero-chevron-right"
                        }
                        class="size-3.5 shrink-0 text-base-content/50"
                      />
                      {bucket.label}
                    </button>
                    <span :if={bucket.children == []} class="flex items-center gap-1.5">
                      <span class="inline-block w-3.5"></span>
                      {bucket.label}
                    </span>
                  </td>
                  <td class="text-right"><.token_count count={bucket.tokens} /></td>
                  <td class="text-right tabular-nums text-base-content/60">
                    {percent_of(bucket.tokens, @composition.total)}
                  </td>
                  <td class="text-right tabular-nums text-base-content/60">
                    {percent_of(bucket.exact_tokens, bucket.tokens)}
                  </td>
                </tr>
                <%= if MapSet.member?(@expanded_buckets, bucket.key) do %>
                  <%= for group <- shown_children(bucket) do %>
                    <%!--
                    An MCP server, or a builtin standing alone. The server
                    row is a parent with the bucket's own chevron idiom;
                    the builtin row is the leaf it already was.
                  --%>
                    <tr
                      id={"session-composition-#{dom_key(group.key)}"}
                      class={["text-xs", group.children != [] && "hover:bg-base-200/50"]}
                    >
                      <td class="pl-10">
                        <button
                          :if={group.children != []}
                          id={"session-composition-toggle-#{dom_key(group.key)}"}
                          type="button"
                          phx-click="composition_group"
                          phx-value-key={group.key}
                          aria-expanded={to_string(MapSet.member?(@expanded_groups, group.key))}
                          class="flex items-center gap-1.5 text-left hover:text-base-content"
                        >
                          <.icon
                            name={
                              if MapSet.member?(@expanded_groups, group.key),
                                do: "hero-chevron-down",
                                else: "hero-chevron-right"
                            }
                            class="size-3 shrink-0 text-base-content/50"
                          />
                          <span class="text-base-content/70">{group.label}</span>
                          <span class="text-base-content/60">
                            MCP server · {length(group.children)} {ngettext(
                              "tool",
                              "tools",
                              length(group.children)
                            )}
                          </span>
                        </button>
                        <.link
                          :if={group.children == []}
                          navigate={
                            Drill.to(
                              {:tool, group.label, session: @session.id, bucket: bucket.key},
                              %{window: session_window(@session), via: @via}
                            )
                          }
                          class="link link-hover text-base-content/70"
                          title="This component, in this session"
                        >
                          {group.label}
                        </.link>
                      </td>
                      <td class="text-right"><.token_count count={group.tokens} /></td>
                      <td class="tabular-nums text-base-content/60">
                        {percent_of(group.tokens, bucket.tokens)} of bucket
                      </td>
                      <td class="text-right tabular-nums text-base-content/60">
                        {percent_of(group.exact_tokens, group.tokens)}
                      </td>
                    </tr>
                    <tr
                      :for={
                        tool <-
                          if(MapSet.member?(@expanded_groups, group.key),
                            do: group.children,
                            else: []
                          )
                      }
                      id={"session-composition-#{dom_key(group.key)}-#{dom_key(tool.name)}"}
                      class="text-xs"
                    >
                      <td class="pl-16">
                        <.link
                          navigate={
                            Drill.to(
                              {:tool, tool.name, session: @session.id, bucket: bucket.key},
                              %{window: session_window(@session), via: @via}
                            )
                          }
                          class="link link-hover text-base-content/60"
                          title="This component, in this session"
                        >
                          {tool.label}
                        </.link>
                      </td>
                      <td class="text-right"><.token_count count={tool.tokens} /></td>
                      <td class="tabular-nums text-base-content/60">
                        {percent_of(tool.tokens, group.tokens)} of server
                      </td>
                      <td class="text-right tabular-nums text-base-content/60">
                        {percent_of(tool.exact_tokens, tool.tokens)}
                      </td>
                    </tr>
                  <% end %>
                  <%!--
                  The tail, said out loud — and the way out carries this
                  session and this bucket, so "see the rest" shows the rest
                  of *this* breakdown rather than the whole population.
                --%>
                  <tr :if={elided_children(bucket)} class="text-xs text-base-content/60">
                    <td class="pl-10">
                      … {elided_children(bucket).count} more — see
                      <.link
                        navigate={
                          Drill.to(
                            {:composition,
                             Filter.put(
                               Filter.put(Filter.new(:requests), {:session, :eq, @session.id}),
                               {:bucket, :eq, bucket.key}
                             )},
                            %{window: session_window(@session), via: @via}
                          )
                        }
                        class="link"
                      >
                        the full breakdown
                      </.link>
                    </td>
                    <td class="text-right">
                      <.token_count count={elided_children(bucket).tokens} />
                    </td>
                    <td colspan="2"></td>
                  </tr>
                <% end %>
              <% end %>
            </tbody>
          </table>
        </div>
      </:table>
    </Breakdown.breakdown>
    """
  end

  # The panel row's calls in Explore, over this session's own span. The
  # session and the name are the clauses; names are metadata, so this carries
  # no content authority.
  defp invocation_explore_href(session, row) do
    ExploreLink.href(%{
      "from" => "tool_calls",
      "time_range" => %{
        "from" => DateTime.to_iso8601(session.started_at),
        "to" => DateTime.to_iso8601(session.last_seen_at || DateTime.utc_now())
      },
      "where" => %{
        "and" => [
          %{"session" => %{"eq" => session.id}},
          %{"attributed_kind" => %{"eq" => row.kind}},
          %{"attributed_name" => %{"eq" => row.name}}
        ]
      },
      "group_by" => ["attributed_source"],
      "aggregate" => [%{"count" => true}],
      "shape" => "table"
    })
  end

  attr :rows, :list, required: true
  attr :session, :map, required: true

  @doc "Displays attributed invocations with session-bounded Explore links."
  @spec invocations_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def invocations_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="invocations"
      page_size={5}
      row_height={40}
      rows={@rows}
      row_id={&"#{&1.kind}-#{:erlang.phash2(&1.name)}"}
    >
      <:col :let={row} label="Name" sort={:name} width={148} class="font-mono text-xs font-medium">
        {row.name}
      </:col>
      <:col :let={row} label="Kind" field={:kind} sort={&kind_label(&1.kind)} width={96}>
        <span class="text-xs text-base-content/60">{kind_label(row.kind)}</span>
      </:col>
      <:col :let={row} label="Calls" sort={:calls} width={108} align="right" class="is-num">
        {delimit(row.calls)}
      </:col>
      <:col :let={row} label="Errors" sort={:errors} width={112} align="right" class="is-num">
        <span :if={row.errors == 0} class="text-base-content/30">0</span>
        <span :if={row.errors > 0} class="text-error">{delimit(row.errors)}</span>
      </:col>
      <:col :let={row} label="Activations" sort={:activations} hidden align="right" class="is-num">
        <span title="Calls that were the activation itself">{delimit(row.activations)}</span>
      </:col>
      <:col :let={row} label="Follow-on calls" sort={:follow_ons} hidden align="right" class="is-num">
        <span title="Calls after an activation in the same turn">
          {delimit(row.follow_ons)}
        </span>
      </:col>
      <:col :let={row} label="Subagent calls" sort={:spawned} hidden align="right" class="is-num">
        <span title="Calls made by subagents spawned under it">{delimit(row.spawned)}</span>
      </:col>
      <:col :let={row} label="Subagents" sort={:subagents} hidden align="right" class="is-num">
        <span :if={is_nil(row.subagents)} class="text-base-content/30">—</span>
        <span :if={row.subagents}>{delimit(row.subagents)}</span>
      </:col>
      <:col :let={row} label="Explore" align="right" width={84}>
        <.link
          navigate={invocation_explore_href(@session, row)}
          class="link link-hover inline-flex items-center gap-1 text-xs"
          title="These calls in Explore"
        >
          <.icon name="hero-magnifying-glass" class="size-3.5" />Explore
        </.link>
      </:col>
    </.live_component>
    """
  end

  attr :rows, :list, required: true
  attr :session_id, :string, required: true
  attr :via, :any, required: true

  @doc "Lists the largest frames by self tokens."
  @spec largest_frames_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def largest_frames_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="largest-frames"
      page_size={5}
      row_height={40}
      rows={@rows}
      row_id={& &1.id}
      row_drill={&frame_href(&1, @session_id, @via)}
      sort={{:self_tokens, :desc}}
    >
      <:col :let={node} label="Frame" sort={:name} class="font-medium">
        <span class="flex items-center gap-2">
          <span
            class="inline-block size-2.5 shrink-0 rounded-[2px]"
            style={"background: var(--flame-#{node.kind}-line)"}
          ></span>
          <span>{node.name}</span>
        </span>
      </:col>
      <:col :let={node} label="Kind" sort={:kind} class="text-xs text-base-content/60">
        {node.kind}
      </:col>
      <:col :let={node} label="Tokens" sort={:self_tokens} align="right" class="is-num">
        <.token_count count={node.self_tokens} />
      </:col>
      <:col :let={node} label="Provenance" sort={:method}>
        <.provenance method={node.method} />
      </:col>
      <:col :let={node} label="Zoom" align="right">
        <button
          id={"largest-#{node.id}-zoom"}
          phx-click="zoom"
          phx-value-key={node.sort_key}
          class="btn btn-xs"
        >
          Zoom
        </button>
      </:col>
    </.live_component>
    """
  end

  attr :rows, :list, required: true
  attr :via, :any, required: true
  attr :clock, :string, required: true

  @doc "Lists the slowest requests and their timing components."
  @spec slowest_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def slowest_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="slowest-requests"
      page_size={5}
      row_height={40}
      rows={@rows}
      row_id={& &1.id}
      row_drill={&Drill.to({:request, &1.id}, %{via: @via})}
      sort={{:ms, :desc}}
    >
      <:col :let={bar} label="Class" sort={:class}>
        <span class="flex items-center gap-2">
          <span
            class="inline-block size-2.5 shrink-0 rounded-[2px]"
            style={"background: var(--flame-#{bar.kind}-line)"}
          ></span>
          <.term axis={:request_class} value={bar.class || "unclassified"} />
        </span>
      </:col>
      <:col :let={bar} label="Started" sort={:started_ms} class="font-mono text-xs">
        <span class="text-base-content/60" data-clock={@clock}>
          {bar_stamp(bar, @clock)}
        </span>
      </:col>
      <:col :let={bar} label={Terms.measure(:ttft)} sort={:ttft_ms} align="right" class="is-num">
        <.duration ms={bar.ttft_ms} />
      </:col>
      <:col
        :let={bar}
        label="Generating"
        field={:generating}
        sort={&generating_ms/1}
        align="right"
        class="is-num"
      >
        <.duration ms={generating_ms(bar)} />
      </:col>
      <:col
        :let={bar}
        label={Terms.measure(:duration)}
        sort={:ms}
        align="right"
        class="is-num font-medium"
      >
        <.duration ms={bar.ms} />
      </:col>
      <:col :let={bar} label="Input → Output" sort={:input_tokens} align="right" class="is-num">
        <.token_count count={bar.input_tokens} />
        <span class="text-base-content/30">→</span>
        <.token_count count={bar.output_tokens} />
      </:col>
      <:col :let={bar} label="Queued behind" sort={:inflight} align="right" class="is-num">
        <span :if={is_nil(bar.inflight)} class="text-base-content/30">—</span>
        <span :if={bar.inflight}>{bar.inflight}</span>
      </:col>
    </.live_component>
    """
  end
end
