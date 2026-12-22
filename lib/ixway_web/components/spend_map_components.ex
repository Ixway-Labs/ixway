defmodule IxwayWeb.SpendMapComponents do
  @moduledoc """
  The Workforce page's spend map panel: an `Ixway.Org.SpendMap` drawn as an
  `IxwayWeb.Treemap`, with the switch that chooses how blocks split, a
  legend, and the same figures as a table.

  A block opens its level of the page (a unit or a person); a group opens
  full-frame (`zoom`) so every session in it can be read; a session opens its
  page. A session is hatched when it shipped nothing: no commit, pull request,
  merge, deployment, release or tag. A session's spend is the *estimated* cost
  of the pull requests it opened, because a PR has no cost of its own
  (ADR-0067). The readout says so wherever it names one.

  Cells use a pull request title first, then the extracted session purpose,
  shipping counts or a short session id. Tooltips include the narrative.
  Summary prose follows the individual narrative gate beside named people.

  The page owns the state: `split` (`group` events, `by=`) and `zoom`
  (`zoom` events, `block=` and `group=`; neither clears it).
  """

  use Phoenix.Component

  import IxwayWeb.Viz

  alias Ixway.Org.{Gate, SpendMap}
  alias Ixway.Query.Filter

  alias IxwayWeb.{
    Breakdown,
    Charts,
    DashboardMetrics,
    DataTable,
    Drill,
    Metric,
    Pagination,
    Terms,
    Treemap
  }

  @split_labels %{activity: "Work", repository: "Project", harness: "AI tool", person: "Person"}
  @split_words %{activity: "work", repository: "project", harness: "AI tool", person: "person"}
  # Groups that name a gap rather than a category: never coloured as one.
  @residual ~w(overhead unplaced unknown none other)

  @doc "The split names a `by=` value may carry, as the page parses them."
  @spec parse_split(value :: String.t() | nil) :: atom() | nil
  def parse_split(value) do
    Enum.find(SpendMap.splits(), &(Atom.to_string(&1) == value))
  end

  @doc "The `block=` value a block's zoom carries."
  @spec block_param(key :: SpendMap.block() | term()) :: String.t()
  def block_param(%{key: key}), do: block_param(key)
  def block_param({grain, id}), do: "#{grain}:#{id}"
  def block_param(key) when is_atom(key), do: Atom.to_string(key)

  attr :id, :string, default: "workforce-map"
  attr :map, :map, required: true, doc: "an `Ixway.Org.SpendMap` result"
  attr :split, :atom, required: true
  attr :zoom, :map, default: nil, doc: "`%{block: param, group: key}`, or nil"
  attr :gate, Gate, required: true
  attr :ctx, :map, required: true
  attr :page, :map, default: nil
  attr :filter, Filter, required: true

  attr :colors, :map,
    default: nil,
    doc:
      "the view's colours for this split's groups, `%{key => hue}` from `colors/2`; the page assigns them once and reuses them in its other coloured panels. Without it the map ranks its own"

  @doc "The panel body: the switch, the zoom trail, the frame and its table."
  @spec spend_map(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def spend_map(assigns) do
    tones = tones(assigns.map, assigns.split, assigns.colors)
    focus = focus(assigns.map, assigns.split, assigns.zoom)

    assigns =
      assigns
      |> assign(:tones, tones)
      |> assign(:focus, focus)
      |> assign(:splits, Enum.map(SpendMap.splits(), &{&1, split_label(&1)}))
      |> assign(:nodes, nodes(assigns, tones, focus))
      |> assign(:session_page, focus_page(focus, assigns.page || Pagination.new()))

    ~H"""
    <div
      id={@id}
      class="space-y-3"
      phx-window-keydown={@focus && "zoom"}
      phx-key={@focus && "Escape"}
    >
      <div class="flex flex-wrap items-center justify-between gap-3 px-4 pt-3">
        <%!-- The total is the hero tile's: this line states only what the map adds --%>
        <p :if={is_nil(@focus)} id={"#{@id}-total"} class="text-sm text-base-content/60">
          {length(@map.blocks)} {if(length(@map.blocks) == 1, do: "part", else: "parts")} · {DashboardMetrics.percent_of(
            shipped_value(@map),
            @map.total.value
          )} to sessions that shipped
        </p>
        <p :if={@focus} id={"#{@id}-trail"} class="flex flex-wrap items-center gap-2 text-sm">
          <button id={"#{@id}-back"} type="button" class="btn btn-xs btn-ghost" phx-click="zoom">
            ← All
          </button>
          <span class="text-base-content/60">{@focus.block.label} /</span>
          <span class="font-medium">{display_group(@map, @split, @focus.group.key)}</span>
          <span class="font-mono text-xs text-base-content/60">
            {amount(@focus.group, @map.measure)} · {sessions_text(@focus.group)}
          </span>
        </p>
        <div class="flex items-center gap-2">
          <span class="ix-label">Split by</span>
          <div class="ix-window" role="group" aria-label="Split each block by">
            <button
              :for={{split, label} <- @splits}
              id={"#{@id}-split-#{split}"}
              type="button"
              phx-click="group"
              phx-value-by={split}
              aria-pressed={to_string(split == @split)}
            >
              {label}
            </button>
          </div>
        </div>
      </div>

      <.viz panel_toggle id={"#{@id}-viz"} title={title(@split, @map.measure)}>
        <:chart>
          <Treemap.treemap
            id={"#{@id}-frame"}
            nodes={@nodes}
            label={"#{title(@split, @map.measure)}: each block a part of this level, each cell a session"}
            empty="No spend in this window"
          />
          <div id={"#{@id}-legend"} class="ix-legend mt-2">
            <span><i class="ix-treemap-key"></i>shipped</span>
            <span><i class="ix-treemap-key is-hatched"></i>no commit, PR or deploy</span>
            <span :for={{key, tone} <- legend(@tones)}>
              <i class={["ix-treemap-key", "is-tone-#{tone_name(tone)}"]}></i>{display_group(
                @map,
                @split,
                key
              )}
            </span>
            <span class="text-muted">
              {if(@focus,
                do: "Esc or ← All to go back",
                else: "Open a block's name · a group's name opens its sessions"
              )}
            </span>
          </div>
        </:chart>
        <:table>
          <div class="overflow-x-auto">
            <%!-- sort: none — blocks by spend, then their groups; conserves to the total --%>
            <table id={"#{@id}-table"} class="table table-sm">
              <thead>
                <tr>
                  <th>Part</th>
                  <th>{split_label(@split)}</th>
                  <th class="text-right">Sessions</th>
                  <th class="text-right">Requests</th>
                  <th class="text-right">
                    {if(@map.measure == :cost, do: "Spend", else: "Input + output")}
                  </th>
                  <th class="text-right">Share</th>
                  <th class="text-right">Shipped</th>
                </tr>
              </thead>
              <tbody>
                <%= for block <- @map.blocks, row <- table_rows(block, @split, @id, @ctx) do %>
                  <tr id={row.id}>
                    <td class="font-medium">
                      <.link :if={row.href} patch={row.href} class="link link-hover">
                        {block.label}
                      </.link>
                      <span :if={is_nil(row.href)}>{block.label}</span>
                    </td>
                    <td>{row.group && display_group(@map, @split, row.group.key)}</td>
                    <td class="text-right font-mono">{DashboardMetrics.delimit(row.sessions)}</td>
                    <td class="text-right font-mono">
                      {DashboardMetrics.delimit(row.figure.requests)}
                    </td>
                    <td class="text-right font-mono">{amount(row.figure, @map.measure)}</td>
                    <td class="text-right font-mono">
                      {DashboardMetrics.percent_of(row.figure.value, @map.total.value)}
                    </td>
                    <td class="text-right font-mono">
                      {DashboardMetrics.percent_of(row.figure.shipped_value, row.figure.value)}
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        </:table>
      </.viz>
      <div :if={@focus} id={"#{@id}-sessions"} class="border-t border-base-300">
        <div class="flex flex-wrap items-center justify-between gap-2 px-4 py-3">
          <h3 class="font-medium">All sessions · {display_group(@map, @split, @focus.group.key)}</h3>
          <.link
            :if={person_href(@split, @focus.group.key, @ctx)}
            patch={person_href(@split, @focus.group.key, @ctx)}
            class="link link-primary"
          >
            Open person overview →
          </.link>
        </div>
        <%!-- sort: none — sessions ranked by spend over the full selected group --%>
        <.live_component
          module={DataTable}
          id={"#{@id}-session-table"}
          rows={elem(@session_page, 0)}
          paginate={false}
          row_id={&(&1.session_id || "none")}
          row_drill={&(&1.session_id && Drill.to({:session, &1.session_id}, @ctx))}
        >
          <:col :let={row} label="Session">
            {if row.session_id, do: String.slice(row.session_id, 0, 8), else: "No session"}
          </:col>
          <:col :let={row} label="Person">
            <span :for={id <- Map.get(row, :principal_ids, [])} class="block">
              <.link
                :if={id not in ["withheld", "unattributed"]}
                patch={Drill.to({:principal, id}, @ctx)}
                class="link link-hover"
              >
                {display_group(@map, :person, id)}
              </.link>
              <span :if={id in ["withheld", "unattributed"]}>{display_group(@map, :person, id)}</span>
            </span>
          </:col>
          <:col :let={row} label="Requests" align="right">
            {DashboardMetrics.delimit(row.requests)}
            <.link
              navigate={requests_href(row, @focus.block, @focus.group, @split, @filter, @ctx)}
              class="link link-primary ml-2"
              aria-label="Open requests in this session and scope"
            >Open →</.link>
          </:col>
          <:col :let={row} label="Spend" align="right">{amount(row, @map.measure)}</:col>
          <:col :let={row} label="Shipped">{if row.shipped?, do: "Shipped", else: "No output"}</:col>
        </.live_component>
        <Pagination.pager
          table="map-sessions"
          meta={elem(@session_page, 1)}
        />
      </div>
    </div>
    """
  end

  defp requests_href(row, block, group, split, filter, ctx) do
    filter =
      case block.key do
        {:unit, id} -> filter |> Filter.drop(:org_unit) |> Filter.put({:org_unit, :eq, id})
        {:principal, id} -> filter |> Filter.drop(:principal) |> Filter.put({:principal, :eq, id})
        :unattributed -> Filter.put(filter, {:principal, :eq, Ixway.Org.unattributed_value()})
        _ -> filter
      end

    filter =
      if split == :person and group.key not in ["withheld", "(other)"],
        do: filter |> Filter.drop(:principal) |> Filter.put({:principal, :eq, group.key}),
        else: filter

    filter =
      if row.session_id,
        do: Filter.put(filter, {:session, :eq, row.session_id}),
        else: Filter.put(filter, {:session, :exists, false})

    Drill.to({:requests, filter}, ctx)
  end

  defp focus_page(nil, page), do: Pagination.page([], page)

  defp focus_page(%{group: group}, page),
    do: Pagination.page(Map.get(group, :session_rows, group.leaves), page)

  defp person_href(:person, id, ctx) when id not in ["withheld", "(other)"],
    do: Drill.to({:principal, id}, ctx)

  defp person_href(_split, _id, _ctx), do: nil

  defp display_group(map, :person, id),
    do: Map.get(Map.get(map, :people, %{}), id, group_label(:person, id))

  defp display_group(_map, split, key), do: group_label(split, key)

  defp title(split, :cost), do: "Spend by #{split_word(split)}"
  defp title(split, :tokens), do: "Tokens by #{split_word(split)}"

  defp split_word(split), do: @split_words[split]
  defp split_label(split), do: @split_labels[split]

  defp shipped_value(map), do: map.blocks |> Enum.map(& &1.shipped_value) |> Enum.sum()

  ## Zoom

  defp focus(_map, _split, nil), do: nil

  defp focus(map, split, %{block: param, group: key}) do
    with %{} = block <- Enum.find(map.blocks, &(block_param(&1) == param)),
         %{} = group <- Enum.find(Map.get(block.splits, split, []), &(&1.key == key)) do
      %{block: block, group: group}
    else
      _gone -> nil
    end
  end

  ## Nodes

  defp nodes(assigns, tones, nil) do
    Enum.map(assigns.map.blocks, &block_node(&1, assigns, tones))
  end

  # One group full-frame: its sessions are the outermost cells.
  defp nodes(assigns, tones, %{block: block, group: group}) do
    leaf_nodes(block, group, assigns, Map.get(tones, group.key))
  end

  defp block_node(block, assigns, tones) do
    %{map: map, split: split, ctx: ctx} = assigns
    id = "#{assigns.id}-b-#{dom_key(block.key)}"

    %{
      id: id,
      value: block.value,
      label: block.label,
      sub:
        "#{amount(block, map.measure)} · #{DashboardMetrics.percent_of(block.value, map.total.value)}",
      href: block_href(block.key, ctx),
      link: :patch,
      tip: %{
        headline: block.label,
        sub:
          "#{amount(block, map.measure)} · #{DashboardMetrics.percent_of(block.value, map.total.value)} of this level",
        detail: block_detail(block),
        note: outputs_text(block.outputs),
        extra:
          if(block.withheld?,
            do: "Withheld by the people settings, so not broken down",
            else:
              "#{DashboardMetrics.percent_of(block.shipped_value, block.value)} went to sessions that shipped"
          )
      },
      children:
        block.splits
        |> Map.get(split, [])
        |> Enum.with_index()
        |> Enum.map(fn {group, i} -> group_node(block, group, "#{id}-g#{i}", assigns, tones) end)
    }
  end

  defp group_node(block, group, id, assigns, tones) do
    %{map: map, split: split} = assigns
    tone = Map.get(tones, group.key)
    label = display_group(map, split, group.key)

    %{
      id: id,
      value: group.value,
      label: label,
      sub: amount(group, map.measure),
      tone: tone,
      zoom: %{block: block_param(block), group: group.key},
      tip: %{
        headline: label,
        sub:
          "#{amount(group, map.measure)} · #{DashboardMetrics.percent_of(group.value, block.value)} of #{block.label}",
        detail: "#{sessions_text(group)} · #{Metric.delimit(group.requests)} requests",
        note:
          "#{DashboardMetrics.percent_of(group.shipped_value, group.value)} went to sessions that shipped",
        extra: "Open to read every session"
      },
      children: leaf_nodes(block, group, assigns, tone, id)
    }
  end

  defp leaf_nodes(block, group, assigns, tone, prefix \\ nil) do
    prefix = prefix || "#{assigns.id}-focus"

    leaves =
      group.leaves
      |> Enum.with_index()
      |> Enum.map(fn {leaf, i} -> leaf_node(block, leaf, "#{prefix}-s#{i}", assigns, tone) end)

    case group.more do
      nil ->
        leaves

      more ->
        leaves ++
          [
            %{
              id: "#{prefix}-more",
              value: more.value,
              label: "#{more.sessions} more sessions",
              sub: amount(more, assigns.map.measure),
              tone: tone,
              zoom: %{block: block_param(block), group: group.key},
              tip: %{
                headline: "#{more.sessions} smaller sessions",
                sub: amount(more, assigns.map.measure),
                detail: "#{Metric.delimit(more.requests)} requests",
                extra: "Open the paginated session list"
              }
            }
          ]
    end
  end

  defp leaf_node(block, leaf, id, assigns, tone) do
    %{map: map, gate: gate, ctx: ctx} = assigns
    details = leaf.session_id && Map.get(map.sessions, leaf.session_id)
    prs = (details && details.pull_requests) || []
    named? = match?({:principal, _}, block.key) or assigns.split == :person
    titles = Enum.map(prs, &pr_text(&1, gate, named?))
    purpose = session_prose(details, :purpose, gate, named?)
    narrative = session_prose(details, :narrative, gate, named?)
    label = leaf_label(leaf, titles, details, purpose)

    %{
      id: id,
      value: leaf.value,
      label: label,
      sub: amount(leaf, map.measure),
      tone: tone,
      hatched: not leaf.shipped?,
      href: leaf.session_id && Drill.to({:session, leaf.session_id}, ctx),
      tip: %{
        headline: label,
        sub: "#{amount(leaf, map.measure)} · #{Metric.delimit(leaf.requests)} requests",
        insight: Enum.join(titles ++ List.wrap(narrative), " · "),
        detail: details && outputs_text(details.outputs),
        note:
          if(prs != [],
            do:
              "Est. cost of its #{plural(length(prs), "PR")}: #{amount(details, map.measure)}, the session's spend"
          ),
        extra: harness_text(details)
      }
    }
  end

  defp session_prose(details, key, gate, named?) do
    text = details && Map.get(details, key)
    text = if named?, do: Gate.prose(gate, text), else: text
    if is_binary(text) and String.trim(text) != "", do: text
  end

  defp leaf_label(%{session_id: nil}, _titles, _details, _purpose), do: "No session"
  defp leaf_label(_leaf, [first | _], _details, _purpose), do: first
  defp leaf_label(_leaf, [], _details, purpose) when is_binary(purpose), do: purpose

  defp leaf_label(%{session_id: id}, [], details, _purpose) do
    case details &&
           details.outputs |> Enum.filter(fn {k, _} -> k in ~w(commit merge deployment) end) do
      [_ | _] = shipped -> outputs_text(Map.new(shipped))
      _nothing -> "Session " <> String.slice(id, 0, 8)
    end
  end

  # A PR's title is prose; beside a named person it is the gate's to show.
  defp pr_text(%{locator: locator, title: title}, gate, named?) do
    title = if named?, do: Gate.prose(gate, title), else: title
    number = pr_number(locator)

    case {number, title} do
      {nil, nil} -> "Pull request"
      {nil, title} -> title
      {number, nil} -> number
      {number, title} -> "#{number} #{title}"
    end
  end

  defp pr_number(locator) when is_binary(locator) do
    case Regex.run(~r{/pull/(\d+)}, locator) do
      [_, n] -> "#" <> n
      nil -> nil
    end
  end

  defp pr_number(_locator), do: nil

  defp harness_text(%{harness: harness}) when is_binary(harness),
    do: Terms.label(:harness, harness)

  defp harness_text(_details), do: nil

  ## Words and numbers

  @doc false
  @spec group_label(split :: :person | :activity | :harness | :repository, key :: String.t()) ::
          String.t()
  def group_label(:person, "unattributed"), do: Terms.missing(:person)
  def group_label(:person, "withheld"), do: "People withheld"
  def group_label(:person, "(other)"), do: "Other people"
  def group_label(:person, key), do: key
  def group_label(_split, "(other)"), do: "Other"
  def group_label(:activity, "overhead"), do: "Overhead"
  def group_label(:activity, "unplaced"), do: "Unplaced"
  def group_label(:activity, key), do: key
  def group_label(:harness, "unknown"), do: Terms.missing(:harness)
  def group_label(:harness, key), do: Terms.label(:harness, key)
  def group_label(:repository, "none"), do: Terms.missing(:repository)
  def group_label(:repository, key), do: String.replace_prefix(key, "github.com/", "")

  defp block_href({:unit, id}, ctx), do: Drill.to({:org_unit, id}, ctx)
  defp block_href({:principal, id}, ctx), do: Drill.to({:principal, id}, ctx)

  defp block_href(:unattributed, ctx),
    do: Drill.to({:principal, Ixway.Org.unattributed_value()}, ctx)

  defp block_href(_key, _ctx), do: nil

  defp block_detail(block) do
    [
      block[:members] && "#{block.members} active",
      "#{block.sessions} #{plural(block.sessions, "session")}",
      "#{Metric.delimit(block.requests)} requests"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp outputs_text(outputs) when map_size(outputs) == 0, do: nil

  defp outputs_text(outputs) do
    [
      {"pull_request", "PR"},
      {"commit", "commit"},
      {"merge", "merge"},
      {"deployment", "deploy"},
      {"release", "release"},
      {"tag", "tag"}
    ]
    |> Enum.flat_map(fn {kind, word} ->
      case Map.get(outputs, kind, 0) do
        0 -> []
        n -> ["#{n} #{plural(n, word)}"]
      end
    end)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  defp sessions_text(group) do
    n = length(group.leaves) + ((group.more && group.more.sessions) || 0)
    "#{n} #{plural(n, "session")}"
  end

  defp amount(figure, :cost), do: Metric.money(figure.cost_usd)

  defp amount(figure, :tokens),
    do: Metric.display(figure.tokens, :count).text <> " input + output"

  # `DashboardMetrics.percent_of/2`, which divides a float whole of 0.0.

  defp plural(1, word), do: word
  defp plural(_n, word), do: word <> "s"

  @doc """
  The view's colours for the groups of `split`: the five largest across the
  whole level take the categorical hues, everything else is neutral. Gaps
  (overhead, unplaced, other) are never ranked. The page calls this once per
  read, shares the result with its other coloured panels, and passes it back
  as `colors`.
  """
  @spec colors(map :: map(), split :: atom()) :: %{optional(term()) => String.t()}
  def colors(map, split) do
    for(block <- map.blocks, group <- Map.get(block.splits, split, []), reduce: %{}) do
      acc -> Map.update(acc, group.key, group.value, &(&1 + group.value))
    end
    |> Enum.reject(fn {key, value} ->
      value <= 0 or key in @residual or key == SpendMap.other_key()
    end)
    |> Breakdown.colors()
  end

  # Each group's tone from the view's colours: a hue becomes its position in
  # the categorical scale, anything the mapping does not name is `:other`.
  # Gaps remain neutral in every split, including the project view.
  defp tones(map, split, colors) do
    colors = colors || colors(map, split)
    palette = Charts.palette()

    for block <- map.blocks, group <- Map.get(block.splits, split, []), into: %{} do
      hue = Breakdown.hue(colors, group.key)
      {group.key, if(group.key in @residual, do: :other, else: palette_tone(palette, hue))}
    end
  end

  defp palette_tone(palette, hue), do: Enum.find_index(palette, &(&1 == hue)) || :other

  defp legend(tones) do
    tones |> Enum.reject(fn {_key, tone} -> tone == :other end) |> Enum.sort_by(&elem(&1, 1))
  end

  defp tone_name(n), do: Enum.at(~w(session agent turn message block), n)

  defp table_rows(block, split, prefix, ctx) do
    href = block_href(block.key, ctx)
    block |> table_rows(split, prefix) |> Enum.map(&Map.put(&1, :href, href))
  end

  defp table_rows(%{withheld?: true} = block, _split, prefix),
    do: [
      %{
        id: "#{prefix}-row-#{dom_key(block.key)}",
        group: nil,
        figure: block,
        sessions: block.sessions
      }
    ]

  defp table_rows(block, split, prefix) do
    block.splits
    |> Map.get(split, [])
    |> Enum.with_index()
    |> Enum.map(fn {group, i} ->
      %{
        id: "#{prefix}-row-#{dom_key(block.key)}-#{i}",
        group: group,
        figure: group,
        sessions: length(group.leaves) + ((group.more && group.more.sessions) || 0)
      }
    end)
  end

  defp dom_key({grain, id}), do: "#{grain}-#{id}"
  defp dom_key(key), do: Atom.to_string(key)
end
