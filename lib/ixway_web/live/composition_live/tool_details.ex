defmodule IxwayWeb.CompositionLive.ToolDetails do
  @moduledoc "Tool usage tables, activity splits and links to admitted session details."

  use IxwayWeb, :html

  import IxwayWeb.ExploreLink, only: [explore_link: 1]

  alias Ixway.Query.Filter

  alias IxwayWeb.{Breakdown, Drill, Pagination, Terms}
  alias IxwayWeb.TurnLive.Index, as: Turns

  defp sort_key(%{name: nil}, :name), do: nil
  defp sort_key(row, :name), do: String.downcase(row.name)
  defp sort_key(row, field), do: Map.get(row, field)

  defp sorted(rows, sort) do
    case sort do
      {nil, _direction} -> rows
      sort -> sort_rows(rows, sort, &sort_key/2)
    end
  end

  @doc "Resolves a session link only within the supplied detail admission."
  @spec session_href(id :: String.t() | nil, admitted :: :all | MapSet.t()) :: String.t() | nil
  def session_href(id, admitted),
    do: Drill.to({:session, id}, %{via: :composition, admitted: admitted})

  # An activity row opens labeled turns only when that list can apply every
  # filter on the focused tool. The unlabeled row has no turn to land on.
  defp activity_turns_href(_assigns, %{activity: "unlabeled"}), do: nil

  defp activity_turns_href(assigns, %{activity: activity}) do
    if Filter.fields(assigns.filter) -- Turns.dims() == [] do
      assigns.filter
      |> Filter.clauses()
      |> Enum.reduce(Filter.new(:turns), &Filter.put(&2, &1))
      |> Filter.put({:tool, :eq, assigns.tool_focus.name})
      |> Filter.put({:activity, :eq, activity})
      |> then(
        &Drill.to({:turns, &1}, %{
          window: assigns.filter.time_range,
          via: :composition,
          reader: assigns.reader
        })
      )
    end
  end

  # Where one labeled call opens: the turn it was issued in, on that
  # session's timeline, with the call's own detail expanded (ADR-0064's
  # in-page anchor). Without a turn — a reingest can nil one — the call
  # address alone still lands on the row.
  # The unlabeled row is the coverage meter, muted beside the activities.
  defp unlabeled_class(%{activity: "unlabeled"}), do: "text-base-content/60"
  defp unlabeled_class(_row), do: nil

  defp call_href(%{session_id: nil}, _admitted), do: nil

  defp call_href(%{session_id: session_id, tool_call_id: call_id} = intent, admitted),
    do:
      Drill.to(
        {:session, session_id, turn: intent[:turn_id], call: call_id},
        %{via: :composition, admitted: admitted}
      )

  defp tool_parts(tools, params) do
    Enum.map(tools, fn tool ->
      %{
        label: tool.name,
        key: tool.name,
        value: tool.tokens,
        drill: tool.name && ~p"/agents/composition?#{Map.put(params, "tool", tool.name)}"
      }
    end)
  end

  # The one wording and placement of unpriced tokens (a sub-line under a

  attr :tools, :list, required: true
  attr :open_tools, :any, required: true
  attr :tool_details, :map, required: true
  attr :total, :any, required: true
  attr :explore, :any, required: true
  attr :filter, :map, required: true
  attr :scope_params, :map, required: true
  attr :sort, :any, required: true
  attr :paging, :any, required: true

  @doc "Displays tokens by tool with sortable, paginated session details."
  @spec tool_breakdown(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def tool_breakdown(assigns) do
    {tools, page} = Pagination.page(sorted(assigns.tools, assigns.sort), assigns.paging)
    assigns = assign(assigns, paged_tools: tools, tools_page: page)

    ~H"""
    <Breakdown.breakdown
      id="composition-tool-tokens"
      default="table"
      title="Tokens by tool"
      subtitle="One row per tool"
      rows={tool_parts(@tools, @scope_params)}
      unit={:tokens}
      total={@total}
      caption="tokens"
      heading="Tool"
      measure={Terms.measure(:attributed_tokens)}
    >
      <:info label="About the tool breakdown">
        Definitions shipped, calls made, results returned. Click a tool for the sessions behind
        it.
      </:info>
      <:actions>
        <.explore_link
          id="composition-tools-explore"
          filter={@filter}
          spec={@explore.tools.spec}
          dropped={@explore.tools.dropped}
        />
      </:actions>
      <:table>
        <div class="overflow-x-auto">
          <table id="composition-tools" data-pagination="server" class="table table-sm">
            <thead>
              <tr>
                <.sort_header label="Tool" field={:name} table="tools" sort={@sort} />
                <th scope="col">Placement</th>
                <.sort_header
                  label={Terms.measure(:attributed_tokens)}
                  field={:tokens}
                  table="tools"
                  sort={@sort}
                  align="right"
                />
                <th scope="col" class="text-right">Share</th>
              </tr>
            </thead>
            <tbody>
              <%= for {tool, index} <- Enum.with_index(@paged_tools) do %>
                <tr
                  id={"composition-tool-#{index}"}
                  class="cursor-pointer hover:bg-base-200/50"
                  phx-click="tool_detail"
                  phx-value-name={tool.name}
                >
                  <%!--
                  The row click expands the sessions behind the tool; the
                  name is the `?tool=` landing this page already answers
                  to — a same-view patch, so the scope and window stay.
                --%>
                  <td class="font-medium">
                    <span class="flex items-center gap-1.5">
                      <.icon
                        name={
                          if MapSet.member?(@open_tools, tool.name),
                            do: "hero-chevron-down",
                            else: "hero-chevron-right"
                        }
                        class="size-3.5 shrink-0 text-base-content/50"
                      />
                      <.link
                        id={"composition-tool-#{index}-focus"}
                        patch={~p"/agents/composition?#{Map.put(@scope_params, "tool", tool.name)}"}
                        class="link link-hover"
                      >
                        {tool.name}
                      </.link>
                    </span>
                  </td>
                  <td class="text-xs text-base-content/60">
                    {Enum.map_join(tool.parts, " · ", &"#{&1.bucket} #{delimit(&1.tokens)}")}
                  </td>
                  <td class="text-right"><.token_count count={tool.tokens} /></td>
                  <td class="text-right tabular-nums">
                    {percent_of(tool.tokens, @total)}
                  </td>
                </tr>
                <%= if MapSet.member?(@open_tools, tool.name) do %>
                  <% detail = @tool_details[tool.name] %>
                  <tr
                    :for={session <- (detail && detail.sessions) || []}
                    id={"composition-tool-#{index}-session-#{session.session_id || "none"}"}
                    class="text-xs"
                  >
                    <td class="pl-10">
                      <.short_id
                        :if={session.session_id}
                        value={session.asserted_key || session.session_id}
                        length={12}
                        href={session_href(session.session_id, detail.admitted)}
                      />
                      <span :if={is_nil(session.session_id)} class="text-base-content/60">
                        outside any session
                      </span>
                    </td>
                    <td class="text-base-content/60">
                      <span :if={session.calls > 0}>
                        {session.calls} call(s)<span :if={session.errors > 0}>, {session.errors} failed</span><span
                          :if={Map.get(session, :unknown, 0) > 0}
                          title="These calls returned a result whose success or failure the harness did not state."
                        >, {session.unknown} outcome unknown</span>
                      </span>
                      <span :if={session.calls == 0} class="text-base-content/60">
                        no paired calls
                      </span>
                    </td>
                    <td class="text-right"><.token_count count={session.tokens} /></td>
                    <td class="text-right tabular-nums text-base-content/60">
                      {percent_of(session.tokens, tool.tokens)}
                    </td>
                  </tr>
                  <tr :if={detail && detail.elided} class="text-xs text-base-content/60">
                    <td class="pl-10">… {detail.elided.count} more session(s)</td>
                    <td></td>
                    <td class="text-right"><.token_count count={detail.elided.tokens} /></td>
                    <td></td>
                  </tr>
                <% end %>
              <% end %>
            </tbody>
          </table>
        </div>

        <.pager meta={@tools_page} table="tools" />
      </:table>
    </Breakdown.breakdown>
    """
  end

  # The page's DataTables, each a function component over only what its
  # cells read. A slot closes over its caller's assigns, and this page's are
  # large; a component keeps the table's copy of them small.
  attr :rows, :list, required: true
  attr :admitted, :any, required: true, doc: "`AccessPolicy.admitted_details/2` over the rows"

  @doc "Pairs extracted tool intents with detail links for admitted sessions."
  @spec call_intents_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def call_intents_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="composition-call-intents"
      rows={@rows}
      row_id={& &1.tool_call_id}
      row_drill={&call_href(&1, @admitted)}
      sort={{:tokens, :desc}}
    >
      <:col :let={intent} label="Intent" sort={:summary} class="max-w-md truncate">
        {intent.summary}
      </:col>
      <:col :let={intent} label={Terms.measure(:attributed_tokens)} sort={:tokens} align="right">
        <.token_count count={intent.tokens} />
      </:col>
      <:col :let={intent} label="Session" sort={:session_id} class="text-xs">
        <.short_id value={intent.session_id} length={12} href={call_href(intent, @admitted)} />
        <span :if={is_nil(intent.session_id)} class="text-base-content/60">
          outside any session
        </span>
      </:col>
    </.live_component>
    """
  end

  # `activity_turns_href/2` reads the filter and the focused tool from these assigns.
  attr :tool_focus, :map, required: true
  attr :reader, :map, required: true, doc: "`AccessPolicy.link_admission/1`"
  attr :filter, Filter, required: true
  attr :drill_key, :any, required: true, doc: "from `drill_key/1`"

  @doc "Breaks a tool’s token usage down by activity, including unlabeled calls."
  @spec activity_split_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def activity_split_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="composition-activity-split"
      rows={@tool_focus.activity_split}
      page_key={{@drill_key, @tool_focus}}
      row_id={& &1.activity}
      row_drill={
        &activity_turns_href(
          %{filter: @filter, tool_focus: @tool_focus, reader: @reader},
          &1
        )
      }
    >
      <:col :let={row} label="Activity" sort={:activity} class="font-medium">
        <span class={unlabeled_class(row)}>
          <.term axis={:activity} value={row.activity} />
        </span>
      </:col>
      <:col :let={row} label={Terms.measure(:attributed_tokens)} sort={:tokens} align="right">
        <span class={unlabeled_class(row)}><.token_count count={row.tokens} /></span>
      </:col>
      <:col
        :let={row}
        label="Share of tool"
        sort={& &1.tokens}
        field={:share}
        align="right"
        class="tabular-nums"
      >
        <span class={unlabeled_class(row)}>
          {percent_of(row.tokens, @tool_focus.detail.total_tokens)}
        </span>
      </:col>
    </.live_component>
    """
  end

  attr :rows, :list, required: true

  @doc "Lists measured usage for the selected tool."
  @spec usage_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def usage_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="composition-usage"
      rows={@rows}
      row_id={& &1.key}
    >
      <:col :let={part} label="Usage" sort={:label}>{part.label}</:col>
      <:col :let={part} label={Terms.measure(:billed_tokens)} sort={:tokens} align="right">
        <.token_count count={part.tokens} />
      </:col>
      <:col :let={part} label={Terms.measure(:spend)} sort={:usd} align="right">
        <.money amount={part.usd} unpriced_count={part.unpriced} />
      </:col>
      <:col :let={part} label="Metered" sort={:unknown_tokens}>
        {delimit(part.requests - part.unknown_tokens)}/{delimit(part.requests)} requests
      </:col>
    </.live_component>
    """
  end

  # `bucket_patch/2` reads the filter, tool, usage and via from these assigns.
end
