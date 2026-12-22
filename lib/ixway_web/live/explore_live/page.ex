defmodule IxwayWeb.ExploreLive.Page do
  @moduledoc "Query controls, measure choices and links from a scoped result to its detail pages."

  use IxwayWeb, :html

  import IxwayWeb.FilterComponents, only: [filter_popover: 1]

  alias Ixway.Query.{Filter, Model, Presenter, Scope, Spec}
  alias Ixway.Query.Model.Surface

  alias IxwayWeb.{
    Charts,
    Drill,
    DurationText,
    ExploreStarters,
    Metric,
    QueryColumns,
    ScopeLine,
    Terms
  }

  # The group-by panel's checklist: columns of one checkbox row each.
  defp dim_list_class, do: "grid grid-cols-1 gap-x-4 sm:grid-cols-2 lg:grid-cols-3"

  defp dim_row_class,
    do: "flex cursor-pointer items-center gap-2 rounded-field px-2 py-1 text-sm hover:bg-base-300"

  # A dotted dimension in a DOM id: `session.archetype` is a legal id and
  # an illegal CSS selector — `#explore-by-session.archetype` reads as an
  # id plus a class — so the dot does not reach one.

  defp dim_id(dim), do: dim |> to_string() |> String.replace(".", "-")

  defp completions_open?(%{items: [_ | _]}), do: true
  defp completions_open?(_completions), do: false

  # The text around the first problem's span, for marking it in place. An
  # empty span — something missing at the end — marks one blank so it shows.
  defp marked_text(assigns) do
    ~H"""
    <p
      :if={@mark}
      id="explore-text-mark"
      class="whitespace-pre-wrap break-all font-mono"
      phx-no-format
    >{@mark.before}<mark class="rounded-sm bg-warning/50 text-base-content">{@mark.mark}</mark>{@mark.rest}</p>
    """
  end

  defp text_mark(text, problems) do
    case Enum.find_value(problems, & &1.span) do
      nil ->
        nil

      {start, stop} ->
        {before, rest} = text |> String.to_charlist() |> Enum.split(start)
        {mark, rest} = Enum.split(rest, max(stop - start, 0))
        mark = if mark == [], do: ~c" ", else: mark
        %{before: List.to_string(before), mark: List.to_string(mark), rest: List.to_string(rest)}
    end
  end

  # What a question says in words, by the reader-facing names ("Spend by
  # model"): the answer's own one-line title, and the label a kept question
  # carries in the library. The spec keeps the schema names.
  @doc "Labels a recent or saved question with the same title as its result."
  @spec summary(spec :: Ixway.Query.Spec.t()) :: String.t()
  def summary(%Spec{} = spec), do: QueryColumns.title(spec)

  ## Drill

  @doc "Builds a row link function for the pages currently available to a signed-in reader."
  @spec drill_builder(caller :: Ixway.Accounts.Scope.t() | nil) ::
          (Ixway.Query.Presenter.Result.t(), map() -> String.t() | nil) | nil
  def drill_builder(nil), do: nil

  # Scoped query permission alone authorizes no other page: each drill asks
  # the page it lands on (`IxwayWeb.Drill`'s `reader`), read fresh on every
  # render, so a reader whose disclosure lapses loses the links with it. An
  # entity row opens its session, request or output page for an org-wide
  # reader only; Explore reads no custody set for its rows.
  def drill_builder(caller) do
    reader = IxwayWeb.AccessPolicy.link_admission(caller)
    if reader.signed_in, do: &drill_href(&1, &2, reader)
  end

  defp drill_href(
         %Presenter.Result{spec: %Spec{group_by: [], aggregate: []}, entity: entity},
         row,
         reader
       ) do
    ctx = %{via: :explore, reader: reader}

    case {entity, row["id"]} do
      {:requests, id} when is_binary(id) -> Drill.to({:request, id}, ctx)
      {:sessions, id} when is_binary(id) -> Drill.to({:session, id}, ctx)
      {:turns, id} when is_binary(id) -> Drill.to({:session, row["session"], turn: id}, ctx)
      {:outputs, id} when is_binary(id) -> Drill.to({:output, id}, ctx)
      {:work_products, _id} -> Drill.to({:session, row["session"], turn: row["turn"]}, ctx)
      {:principals, id} when is_binary(id) -> Drill.to({:principal, id}, ctx)
      {:org_units, id} when is_binary(id) -> Drill.to({:org_unit, id}, ctx)
      _other -> nil
    end
  end

  defp drill_href(result, row, reader) do
    case Presenter.drill(result, row) do
      nil -> nil
      target -> Drill.to(target, %{via: :explore, reader: reader})
    end
  end

  # The drill, when any row of this result has a page that admits the reader;
  # otherwise none, and the page says why the rows are plain.
  defp linked_drill(nil, _result), do: nil

  defp linked_drill(drill, result),
    do: if(Enum.any?(result.rows, &drill.(result, &1)), do: drill)

  # The question library's two page links, each offered where its page opens.
  defp activation_href(reader),
    do:
      Drill.to(
        {:composition, Filter.new(:requests), :activations},
        %{window: :week, via: :explore, reader: reader}
      )

  defp people_href(reader),
    do:
      Drill.to({:workforce, Filter.new(:requests)}, %{
        window: :week,
        via: :explore,
        reader: reader
      })

  # Reader-facing headers, and unit money for the cost of ONE request (a
  # mean, percentile or extreme); sums of cost stay at cents.
  defp measure_columns(result), do: QueryColumns.measures(result)
  defp display_columns(result), do: QueryColumns.display(result)

  defp dim_column(result),
    do: result |> QueryColumns.display() |> Enum.find(&(&1.kind == :dimension))

  # A bar or donut part: the dimension value by its reader-facing label.
  defp chart_parts(result) do
    dim = dim_column(result)
    measure = hd(measure_columns(result))

    Enum.map(
      result.rows,
      &%{label: QueryColumns.value_label(dim, &1[dim.name]), value: &1[measure.name]}
    )
  end

  defp export_href(result, prose?, scope) do
    encoded = result.spec |> Spec.to_map() |> Jason.encode!() |> Base.url_encode64(padding: false)
    params = [spec: encoded] ++ if(prose?, do: [prose: true], else: [])

    params =
      if is_list(scope.requested_projects),
        do: params ++ [projects: scope.requested_projects],
        else: params

    ~p"/explore/export.csv?#{params}"
  end

  defp export_allowed?(scope, action) do
    scope = Scope.refresh(scope)

    is_list(scope.projects) and scope.projects != [] and
      Enum.all?(scope.projects, &Ixway.Access.allowed?(scope.caller, action, &1))
  end

  defp prose?(result), do: Enum.any?(result.columns, &(&1.type == :prose))

  # A chart's accessible name: the question it answers, not its shape.
  defp chart_label(result), do: summary(result.spec)

  # `{value, label}`: the value is the schema name the spec orders by, the
  # label the reader-facing name of the same column.
  defp order_choices(entity, group_time, group_dims, aggs, groupable) do
    grouped =
      group_time != "" or group_dims != [] or
        Enum.any?(aggs, &(&1.agg != ""))

    if grouped,
      do:
        time_choice(group_time) ++
          Enum.map(group_dims, &{&1, Terms.query_dimension(entity, &1)}) ++
          agg_aliases(entity, aggs),
      else: Enum.map(groupable, &{Atom.to_string(&1), Terms.query_dimension(entity, &1)})
  end

  defp time_choice(""), do: []
  defp time_choice(_grain), do: [{"time", Terms.measure(:time)}]

  defp agg_aliases(entity, aggs) do
    for %{agg: agg, measure: measure} <- aggs, agg != "" do
      value = if agg in ["count", "error_rate"], do: agg, else: "#{agg}_#{measure}"
      {value, Terms.query_aggregate(entity, agg, if(measure != "", do: measure))}
    end
  end

  ## Render

  @unit_order [:usd, :tokens, :ms, :minutes, :count, :ratio, :bytes]

  defp unit_label(:usd), do: "Money"
  defp unit_label(:tokens), do: "Tokens"
  defp unit_label(:ms), do: "Latency"
  defp unit_label(:minutes), do: "Duration"
  defp unit_label(:count), do: "Counts"
  defp unit_label(:ratio), do: "Rates"
  defp unit_label(:bytes), do: "Size"
  defp unit_label(other), do: other |> to_string() |> String.capitalize()

  # Measures grouped by what they are measured in, so a list of twenty-odd
  # reads as four short ones. Every option carries the measure's own written
  # description — the page used to render `total_input_tokens` as a bare
  # word and leave the reader to guess which tokens.
  defp measure_groups(measures) do
    measures
    |> Enum.group_by(& &1.unit)
    |> Enum.sort_by(fn {unit, _} -> Enum.find_index(@unit_order, &(&1 == unit)) || 99 end)
    |> Enum.map(fn {unit, ms} -> {unit_label(unit), Enum.sort_by(ms, & &1.name)} end)
  end

  # Measures read by their reader-facing names (`IxwayWeb.Terms`); the
  # catalog's key stays the option value, so saved and linked queries keep
  # working. The hint is the one-line definition where Terms has one (a
  # measure that differs from the entity's own list says how), else the
  # catalog's own description.
  defp measure_label(entity, %{name: name}), do: Terms.query_measure(entity, name)

  defp measure_hint(entity, %{name: name, description: description}),
    do: Terms.query_measure_definition(entity, name) || description

  defp measure_by_name(_entity, ""), do: nil

  defp measure_by_name(entity, name),
    do: Enum.find(Model.measures(entity), &(Atom.to_string(&1.name) == name))

  # Only the aggregations the chosen measure declares. Two independent
  # selects could name `p99` of a measure that has no p99, and the planner
  # would rightly refuse it; a combination that cannot be asked for is not
  # offered instead.
  @doc "Lists aggregations supported by the selected measure for both form and submission."
  @spec agg_options(entity :: Ixway.Query.Model.entity(), measure_name :: String.t()) :: [atom()]
  def agg_options(entity, measure_name) do
    case measure_by_name(entity, measure_name) do
      nil -> [:count]
      measure -> measure.aggs
    end
  end

  # A slot is a label around a native select: the label draws the slot and
  # its caret, the select inside is stripped to bare text, so the form keeps
  # the control it always had.
  defp slot_select,
    do:
      "cursor-pointer appearance-none truncate border-0 bg-transparent p-0 font-[inherit] text-[inherit] outline-none *:bg-base-100 *:text-base-content"

  defp slot_focus,
    do: "focus-within:outline-2 focus-within:outline-offset-2 focus-within:outline-base-content"

  defp shape_icon(:table), do: "hero-table-cells"
  defp shape_icon(:stat), do: "hero-hashtag"
  defp shape_icon(:timeseries), do: "hero-presentation-chart-line"
  defp shape_icon(:bar), do: "hero-chart-bar"
  defp shape_icon(:pie), do: "hero-chart-pie"
  defp shape_icon(:histogram), do: "hero-signal"

  # The page is a snapshot: the query's own window (when its spec has one),
  # the entity and the grouped row count as the population, and when it was read.
  defp explore_scope(entity, nil, _read_at),
    do:
      ScopeLine.read(nil, nil, nil, extra: [entity |> Terms.query_entity() |> String.downcase()])

  defp explore_scope(entity, result, read_at),
    do:
      ScopeLine.read(result.spec.filter, {result.row_count, "row"}, read_at,
        extra: [entity |> Terms.query_entity() |> String.downcase()]
      )

  @doc "Renders the builder, saved questions, result and available drills."
  @spec render(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:explore}
    >
      <div class="flex flex-col gap-4">
        <.page_heading
          title="Data Explorer"
          scope={explore_scope(@entity, @result, @read_at)}
          ask={%{page: "Data Explorer", entity: Terms.query_entity(@entity)}}
          current_scope={@current_scope}
        >
          <:info label="About Data Explorer">
            Build a question about this gateway's own data, one line at a time — read-only, over the published model.
          </:info>
          <:aside>
            <.link
              :if={IxwayWeb.Dashboards.exposed?()}
              navigate={~p"/dashboards"}
              class="link link-hover text-xs text-base-content/60"
            >
              Dashboards
            </.link>
            <.link navigate={~p"/api-docs"} class="link link-hover text-xs text-base-content/60">API</.link>
          </:aside>
        </.page_heading>

        <%!--
          The question, as one sentence over two forms. `#explore-builder`
          owns what is being asked; `#explore-filters` owns what it is
          asked over. Keeping them separate is what lets each keep the
          event contract and the round-trip it already had — a filter
          control and a group-by checkbox cannot share a form without one
          of them posting into the other's handler.
        --%>
        <section class="flex flex-col gap-3 rounded-box border border-base-300 bg-base-100 p-4">
          <%!--
            The typed twin of the sentence below (ADR-0068's text grammar).
            Its own form, for the same reason the sentence is two: its
            `phx-change` must not post into the builder's handler. The list
            of suggestions renders inline under the box — like the pickers,
            it needs no z-index and cannot be clipped.
          --%>
          <form
            id="explore-text-form"
            phx-change="text"
            phx-submit="run_text"
            class="flex flex-col gap-1"
          >
            <div class="flex flex-wrap items-baseline justify-between gap-2">
              <label for="explore-text" class="text-xs font-medium text-base-content/70">
                Type the question, or build it below — each follows the other
              </label>
              <details id="explore-text-help" class="text-xs text-base-content/70">
                <summary class="cursor-pointer select-none">Syntax</summary>
                <dl class="mt-2 grid grid-cols-[auto_1fr] gap-x-3 gap-y-1">
                  <dt><code>model:claude</code></dt>
                  <dd>equals; <code>not model:claude</code> for not</dd>
                  <dt><code>model:(a or b)</code></dt>
                  <dd>any of; values with spaces go in "double quotes"</dd>
                  <dt><code>model:claude*</code></dt>
                  <dd>starts with; <code>summary:*retry*</code> contains</dd>
                  <dt><code>model:*</code></dt>
                  <dd>has a value</dd>
                  <dt><code>http_status >= 500</code></dt>
                  <dd>compare; <code>http_status:[400 TO 499]</code> for a range</dd>
                  <dt><code>since:7d</code></dt>
                  <dd>time range: 1h, 24h, 7d, 30d, 90d, today, last_month…</dd>
                  <dt><code>and</code> · <code>or</code> · <code>( )</code></dt>
                  <dd><code>and</code> may be left out and binds tighter than <code>or</code></dd>
                  <dt><code>| stats</code></dt>
                  <dd>
                    <code>sum(cost_usd) as spend, count() by model, time(day)</code>
                  </dd>
                  <dt><code>| sort</code></dt>
                  <dd>
                    <code>-spend</code>
                    for descending; then <code>| limit 10</code>, <code>| shape bar</code>
                  </dd>
                </dl>
              </details>
            </div>
            <div id="explore-text-box" phx-hook=".QueryText" class="flex flex-col gap-1">
              <input
                id="explore-text"
                name="text"
                type="text"
                value={@text}
                phx-debounce="300"
                autocomplete="off"
                autocapitalize="off"
                spellcheck="false"
                role="combobox"
                aria-autocomplete="list"
                aria-controls="explore-completions"
                aria-expanded={to_string(completions_open?(@completions))}
                aria-describedby="explore-text-hint"
                aria-invalid={to_string(@text_problems != [])}
                placeholder="requests since:7d | stats sum(cost_usd) as spend by model"
                class={[
                  "input input-sm input-bordered w-full font-mono",
                  @text_problems != [] && "input-warning"
                ]}
              />
              <ul
                :if={completions_open?(@completions)}
                id="explore-completions"
                role="listbox"
                aria-label="suggestions"
                class="max-h-64 overflow-y-auto rounded-box border border-base-300 bg-base-100 py-1 text-xs"
              >
                <li
                  :for={{item, i} <- Enum.with_index(@completions.items)}
                  id={"explore-completion-#{i}"}
                  role="option"
                  aria-selected="false"
                  data-completion
                  data-value={item.value}
                  data-from={@completions.from}
                  data-to={@completions.to}
                  class="flex cursor-pointer items-baseline gap-3 px-3 py-1 hover:bg-base-200"
                >
                  <span class="shrink-0 font-mono">{item.label}</span>
                  <span class="truncate text-base-content/70">{item.detail}</span>
                </li>
              </ul>
            </div>
            <div
              :if={@text_problems != []}
              id="explore-text-problems"
              role="alert"
              class="rounded-box border border-warning/40 bg-warning/10 p-2 text-xs"
            >
              <%!--
                The query echoed character for character, so the mark sits
                under the text it names: nothing between the tags, and
                `phx-no-format` so the formatter cannot indent it again
                inside a whitespace-preserving element.
              --%>
              <.marked_text mark={text_mark(@text, @text_problems)} />
              <ul class="mt-1 flex flex-col gap-0.5">
                <li :for={p <- @text_problems}>
                  <span :if={p.span} class="font-mono text-base-content/70">
                    col {elem(p.span, 0) + 1}
                  </span>
                  {p.message}
                </li>
              </ul>
            </div>
            <p id="explore-text-hint" class="text-xs text-base-content/70">
              Choose with ↑ or ↓. Tab or Enter accepts. Esc closes suggestions. Otherwise Enter runs.
            </p>
            <script :type={Phoenix.LiveView.ColocatedHook} name=".QueryText">
              // Convert UTF-16 selection offsets to server codepoints.
              const codepoints = text => Array.from(text).length

              export default {
                mounted() {
                  this.input = this.el.querySelector("#explore-text")
                  this.active = -1
                  this.ask = () => {
                    clearTimeout(this.timer)
                    this.timer = setTimeout(() => {
                      const at = this.input.selectionStart ?? this.input.value.length
                      this.pushEvent("complete", {
                        text: this.input.value,
                        cursor: codepoints(this.input.value.slice(0, at))
                      })
                    }, 100)
                  }
                  this.input.addEventListener("input", this.ask)
                  this.input.addEventListener("click", this.ask)
                  this.input.addEventListener("focus", this.ask)
                  this.input.addEventListener("keyup", e => {
                    if (["ArrowLeft", "ArrowRight", "Home", "End"].includes(e.key)) this.ask()
                  })
                  this.input.addEventListener("blur", () => {
                    clearTimeout(this.timer)
                    this.timer = setTimeout(() => this.pushEvent("complete_close", {}), 150)
                  })
                  this.input.addEventListener("keydown", e => this.key(e))
                  // mousedown, not click: taking the item before the input
                  // blurs keeps the list from closing under the pointer.
                  this.el.addEventListener("mousedown", e => {
                    const item = e.target.closest("[data-completion]")
                    if (item) { e.preventDefault(); this.accept(item) }
                  })
                },
                updated() { this.active = -1; this.highlight() },
                items() { return Array.from(this.el.querySelectorAll("[data-completion]")) },
                highlight() {
                  const items = this.items()
                  items.forEach((el, i) => {
                    el.setAttribute("aria-selected", i === this.active ? "true" : "false")
                    el.classList.toggle("bg-base-200", i === this.active)
                  })
                  const current = items[this.active]
                  if (current) {
                    this.input.setAttribute("aria-activedescendant", current.id)
                    current.scrollIntoView({block: "nearest"})
                  } else {
                    this.input.removeAttribute("aria-activedescendant")
                  }
                },
                key(e) {
                  const items = this.items()
                  if (!items.length) return
                  if (e.key === "ArrowDown" || e.key === "ArrowUp") {
                    e.preventDefault()
                    const step = e.key === "ArrowDown" ? 1 : -1
                    this.active = (this.active + step + items.length) % items.length
                    this.highlight()
                  } else if ((e.key === "Tab" || e.key === "Enter") && this.active >= 0) {
                    // Only once a suggestion is chosen: otherwise Tab leaves
                    // the box and Enter runs the question.
                    e.preventDefault()
                    this.accept(items[this.active])
                  } else if (e.key === "Escape") {
                    e.preventDefault()
                    this.pushEvent("complete_close", {})
                  }
                },
                accept(item) {
                  const chars = Array.from(this.input.value)
                  const head = chars.slice(0, Number(item.dataset.from)).join("")
                  const tail = chars.slice(Number(item.dataset.to)).join("")
                  this.input.value = head + item.dataset.value + tail
                  const caret = head.length + item.dataset.value.length
                  this.input.focus()
                  this.input.setSelectionRange(caret, caret)
                  this.active = -1
                  this.input.dispatchEvent(new Event("input", {bubbles: true}))
                }
              }
            </script>
          </form>

          <form id="explore-builder" phx-change="builder" class="flex flex-col gap-2">
            <div class="ix-sentence">
              <span>Show</span>

              <div class="flex min-w-0 flex-wrap items-center gap-2">
                <div
                  :for={{a, i} <- Enum.with_index(@aggs)}
                  id={"explore-agg-#{i}"}
                  class="flex min-w-0 max-w-full items-center gap-1"
                >
                  <label class={["ix-slot", slot_focus()]}>
                    <IxwayWeb.CoreComponents.native_picker
                      name={"agg[#{i}][measure]"}
                      class={[slot_select(), "max-w-[22rem]"]}
                      aria-label="measure"
                    >
                      <option value="" selected={a.measure == ""}>how many rows</option>
                      <optgroup :for={{group, ms} <- measure_groups(@measures)} label={group}>
                        <option
                          :for={m <- ms}
                          value={m.name}
                          title={measure_hint(@entity, m)}
                          selected={a.measure == Atom.to_string(m.name)}
                        >
                          {measure_label(@entity, m)} — {measure_hint(@entity, m)}
                        </option>
                      </optgroup>
                    </IxwayWeb.CoreComponents.native_picker>
                  </label>
                  <label class={["ix-slot", slot_focus()]}>
                    <IxwayWeb.CoreComponents.native_picker
                      name={"agg[#{i}][agg]"}
                      class={slot_select()}
                      aria-label="aggregation"
                    >
                      <option
                        :for={agg <- agg_options(@entity, a.measure)}
                        value={agg}
                        selected={a.agg == Atom.to_string(agg)}
                      >
                        {Terms.query_aggregation(agg)}
                      </option>
                    </IxwayWeb.CoreComponents.native_picker>
                  </label>
                  <button
                    :if={length(@aggs) > 1}
                    type="button"
                    phx-click="remove_agg"
                    phx-value-index={i}
                    class="btn btn-sm btn-ghost"
                    aria-label="remove measure"
                  >
                    ✕
                  </button>
                </div>

                <button
                  type="button"
                  id="explore-add-agg"
                  phx-click="add_agg"
                  class="ix-slot is-add"
                >
                  <.icon name="hero-plus" class="size-3" /> measure
                </button>
              </div>

              <span>of</span>
              <label class={["ix-slot", slot_focus()]}>
                <IxwayWeb.CoreComponents.native_picker
                  id="explore-entity"
                  name="entity"
                  class={slot_select()}
                  aria-label="entity"
                >
                  <option :for={e <- @entities} value={e} selected={e == @entity}>
                    {Terms.query_entity(e)}
                  </option>
                </IxwayWeb.CoreComponents.native_picker>
              </label>
            </div>

            <div class="ix-sentence">
              <span>by</span>

              <label class={["ix-slot", slot_focus()]}>
                <IxwayWeb.CoreComponents.native_picker
                  id="explore-group-time"
                  name="group_time"
                  class={slot_select()}
                  aria-label="time bucket"
                >
                  <option value="" selected={@group_time == ""}>no time bucket</option>
                  <option
                    :for={g <- Surface.grains()}
                    value={g}
                    selected={@group_time == Atom.to_string(g)}
                  >
                    every {g}
                  </option>
                </IxwayWeb.CoreComponents.native_picker>
              </label>

              <%!--
                The chosen dimensions read in the sentence; the whole list
                lives one click away. Both write `group_dims` — the chip's
                ✕ through `toggle_dim`, the panel's checkboxes as this
                form's own inputs — so the two can never disagree.
              --%>
              <span
                :for={d <- @group_dims}
                id={"explore-by-#{dim_id(d)}"}
                class="ix-chip"
                title={d}
              >
                {Terms.query_dimension(@entity, d)}
                <button
                  type="button"
                  phx-click="toggle_dim"
                  phx-value-dim={d}
                  aria-label={"Stop splitting by #{Terms.query_dimension(@entity, d)}"}
                  class="ix-chip-x"
                >
                  ✕
                </button>
              </span>

              <button
                id="explore-add-dim"
                type="button"
                phx-click="toggle_panel"
                phx-value-panel="dims"
                aria-expanded={to_string(@open_panel == "dims")}
                aria-controls="explore-dim-panel"
                class={[
                  "ix-slot is-add",
                  @open_panel == "dims" && "btn-active"
                ]}
              >
                <.icon
                  name={if @open_panel == "dims", do: "hero-minus", else: "hero-plus"}
                  class="size-3"
                />
                {if @open_panel == "dims", do: "done", else: "dimension"}
              </button>
            </div>

            <%!--
              In flow and hidden by class, not a floating menu on
              `:focus-within`: every checkbox below is an input of this
              form, so each click re-renders the panel, and a panel held
              open by focus would shut on the first dimension picked.
            --%>
            <div
              id="explore-dim-panel"
              phx-window-keydown={@open_panel == "dims" && "toggle_panel"}
              phx-key="Escape"
              phx-value-panel="dims"
              class={[
                "max-h-96 overflow-y-auto rounded-box border border-base-300 bg-base-200 p-4",
                @open_panel != "dims" && "hidden"
              ]}
            >
              <p class="mb-3 border-b border-base-300 pb-2 text-xs text-base-content/70">
                Split the answer into one row per value. Hover a name for what it means.
              </p>
              <%!--
                A checklist, as the filter bar's multi-value controls are: a
                field of toggle cells read as noise once an entity had forty
                dimensions.
              --%>
              <div id="explore-group-dims" class={dim_list_class()}>
                <label
                  :for={d <- @groupable}
                  title={Model.field(@entity, d).description}
                  class={dim_row_class()}
                >
                  <input
                    type="checkbox"
                    name="group_dims[]"
                    value={d}
                    checked={Atom.to_string(d) in @group_dims}
                    class="checkbox checkbox-xs checkbox-primary"
                  />
                  <span class="min-w-0 flex-1 truncate">{Terms.query_dimension(@entity, d)}</span>
                </label>
              </div>

              <%!--
                The same picker reaches the entity's `:one` joins, because
                the planner does: a request's labels are columns of its
                session, and asking for them was a spec you could write
                and not a question you could build.
              --%>
              <div :if={@joined_groupable != []} class="mt-4">
                <h4 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/70">
                  From a related record
                </h4>
                <div id="explore-group-dims-joined" class={dim_list_class()}>
                  <label :for={f <- @joined_groupable} title={f.description} class={dim_row_class()}>
                    <input
                      type="checkbox"
                      name="group_dims[]"
                      value={f.name}
                      checked={Atom.to_string(f.name) in @group_dims}
                      class="checkbox checkbox-xs checkbox-primary"
                    />
                    <span class="min-w-0 flex-1 truncate">{f.label}</span>
                  </label>
                </div>
              </div>
            </div>

            <%!--
              Hidden by class rather than unrendered: a control that stopped
              posting would be reset to its default by the next keystroke in
              the form beside it.
            --%>
            <div class={[
              "mt-1 flex flex-wrap items-end gap-4 border-t border-base-300 pt-3",
              !@advanced && "hidden"
            ]}>
              <label class="form-control">
                <span class="label-text text-xs font-medium text-base-content/60">Order</span>
                <div class="join">
                  <IxwayWeb.CoreComponents.native_picker
                    id="explore-order"
                    name="order_name"
                    class="select select-sm select-bordered join-item min-w-[8rem]"
                  >
                    <option value="" selected={@order_name == ""}>default</option>
                    <option
                      :for={
                        {c, label} <-
                          order_choices(@entity, @group_time, @group_dims, @aggs, @groupable)
                      }
                      value={c}
                      selected={@order_name == c}
                    >
                      {label}
                    </option>
                  </IxwayWeb.CoreComponents.native_picker>
                  <IxwayWeb.CoreComponents.native_picker
                    id="explore-order-dir"
                    name="order_dir"
                    class="select select-sm select-bordered join-item min-w-[8rem]"
                  >
                    <option value="desc" selected={@order_dir == "desc"}>desc</option>
                    <option value="asc" selected={@order_dir == "asc"}>asc</option>
                  </IxwayWeb.CoreComponents.native_picker>
                </div>
              </label>
              <label class="form-control">
                <span class="label-text text-xs font-medium text-base-content/60">Limit</span>
                <input
                  id="explore-limit"
                  type="number"
                  name="limit"
                  min="1"
                  value={@limit}
                  placeholder="1000"
                  class="input input-sm input-bordered w-28"
                />
              </label>
              <label :if={@shape == "histogram"} class="form-control">
                <span class="label-text text-xs font-medium text-base-content/60">Bins</span>
                <input
                  id="explore-bins"
                  type="number"
                  name="bins"
                  min="1"
                  max="200"
                  value={@bins}
                  placeholder="20"
                  class="input input-sm input-bordered w-24"
                />
              </label>
              <%!--
                Shape's own affordance is the switcher over the result, where
                the choice belongs. It stays a field of this form as well:
                every other knob of the spec is here, and a control the form
                does not carry is one the next keystroke resets.
              --%>
              <label class="form-control">
                <span class="label-text text-xs font-medium text-base-content/60">Shape</span>
                <IxwayWeb.CoreComponents.native_picker
                  id="explore-shape"
                  name="shape"
                  class="select select-sm select-bordered min-w-[8rem]"
                >
                  <option :for={s <- Spec.shapes()} value={s} selected={@shape == Atom.to_string(s)}>
                    {s}
                  </option>
                </IxwayWeb.CoreComponents.native_picker>
              </label>
            </div>
          </form>

          <.filter_popover
            id="explore-filters"
            prefix="explore-filter"
            dims={@dims}
            filter={@filter}
            opts={@filter_opts}
            options={@options}
            open={@open_panel == "filters"}
            more={@more_fields}
          />

          <div class="flex flex-wrap items-center gap-3 border-t border-base-300 pt-3">
            <p class="min-w-0 flex-1 text-xs text-base-content/60">
              {Model.view(@entity).description}
            </p>
            <button
              id="explore-advanced"
              type="button"
              phx-click="toggle_advanced"
              aria-expanded={to_string(@advanced)}
              class="btn btn-ghost btn-xs gap-1"
            >
              <.icon
                name={if @advanced, do: "hero-chevron-down", else: "hero-chevron-right"}
                class="size-3"
              /> Advanced
            </button>
            <button id="explore-run" type="button" phx-click="run" class="btn btn-primary btn-sm">
              Run
            </button>
          </div>
        </section>

        <%!--
          The wire form, and the SQL it planned to. Advanced because a
          reader who wants it knows to ask, and one who does not was being
          shown a sentence written for us.
        --%>
        <div class={["grid gap-4 lg:grid-cols-2", !@advanced && "hidden"]}>
          <form
            id="explore-spec-form"
            phx-submit="run_json"
            class="rounded-box border border-base-300 bg-base-100 p-3"
          >
            <div class="flex items-center justify-between">
              <span class="text-xs font-medium text-base-content/60">
                The question as Ask writes it and the query API takes it
              </span>
              <div class="flex gap-2">
                <button
                  type="button"
                  id="explore-copy"
                  phx-hook=".CopySpec"
                  class="btn btn-ghost btn-xs"
                >copy</button>
                <button type="submit" id="explore-run-json" class="btn btn-ghost btn-xs">run this</button>
              </div>
            </div>
            <textarea
              id="explore-spec"
              name="spec"
              rows="12"
              spellcheck="false"
              class="textarea textarea-bordered mt-2 w-full font-mono text-xs"
            >{@spec_json}</textarea>
            <p id="explore-api-hint" class="mt-2 text-xs text-base-content/60">
              For a scheduled pull, send this JSON to
              <code phx-no-curly-interpolation>POST /api/admin/query</code>
              with the deployment's admin bearer token for JSON. CSV export requires a browser session.
            </p>
            <script :type={Phoenix.LiveView.ColocatedHook} name=".CopySpec">
              export default {
                mounted() {
                  this.el.addEventListener("click", () => {
                    const text = document.getElementById("explore-spec").value
                    if (navigator.clipboard) navigator.clipboard.writeText(text)
                  })
                }
              }
            </script>
          </form>

          <div class="min-w-0 rounded-box border border-base-300 bg-base-100 p-3">
            <span class="text-xs font-medium text-base-content/60">The SQL the planner ran</span>
            <pre
              :if={@sql}
              id="explore-sql"
              class="mt-2 max-h-80 min-w-0 overflow-auto whitespace-pre-wrap font-mono text-xs"
            >{@sql}</pre>
            <p :if={is_nil(@sql)} class="mt-2 text-xs text-base-content/60">
              Run a question and the statement it planned to shows here.
            </p>
          </div>
        </div>

        <div :if={@problems != []} id="explore-problems" class="alert alert-warning text-sm">
          <ul class="list-disc pl-4">
            <li :for={p <- @problems}><code>{p.path}</code> — {p.message}</li>
          </ul>
        </div>
        <div :if={@error} id="explore-error" class="alert alert-error text-sm">{@error}</div>

        <section :if={@result} id="explore-result" class="flex flex-col gap-3">
          <div class="flex flex-wrap items-center gap-x-3 gap-y-2">
            <h2 class="min-w-0 text-base font-semibold">{summary(@result.spec)}</h2>

            <%!--
              Shape belongs with the answer, not the question: it is a
              choice about how to read what came back. Changing it re-runs,
              because `histogram` is a different plan, not a different draw.
            --%>
            <div class="ix-shape ml-auto" role="group" aria-label="Shape">
              <button
                :for={s <- Spec.shapes()}
                id={"explore-shape-#{s}"}
                type="button"
                phx-click="shape"
                phx-value-shape={s}
                aria-pressed={to_string(@shape == Atom.to_string(s))}
                aria-label={to_string(s)}
                title={to_string(s)}
              >
                <.icon name={shape_icon(s)} class="size-3.5" />
              </button>
            </div>
          </div>

          <form
            :if={IxwayWeb.Dashboards.exposed?()}
            id="explore-add-dashboard"
            phx-submit="add_to_dashboard"
            class="flex flex-wrap items-center gap-2"
          >
            <label for="explore-add-dashboard-target" class="text-xs">Add to dashboard</label>
            <IxwayWeb.CoreComponents.native_picker
              id="explore-add-dashboard-target"
              name="dashboard"
              class="select select-xs select-bordered"
            >
              <option value="">New dashboard</option>
              <option :for={d <- @my_dashboards} value={d.id}>{d.name}</option>
            </IxwayWeb.CoreComponents.native_picker>
            <input
              id="explore-add-dashboard-name"
              name="new_name"
              placeholder="name, for a new dashboard"
              maxlength="120"
              class="input input-xs input-bordered"
            />
            <button type="submit" class="btn btn-xs">Add</button>
          </form>

          <div class="flex flex-wrap items-center gap-3 text-xs text-base-content/60">
            <span id="explore-result-meta">
              {Metric.delimit(@result.row_count)} rows · {DurationText.format(@result.elapsed_ms)} · {@result.shape} · result {@result.result_id}
            </span>
            <span :if={@result.truncated} id="explore-truncated" class="badge badge-warning badge-sm">
              truncated at the row cap
            </span>
            <span
              :if={@result.more and not @result.truncated}
              id="explore-more"
              class="badge badge-ghost badge-sm"
            >
              more rows exist past this limit
            </span>
            <span :for={note <- @result.notes} class="badge badge-ghost badge-sm">{note}</span>
            <span
              :if={
                export_allowed?(@scope, :export_aggregate) or export_allowed?(@scope, :export_content)
              }
              class="ml-auto flex flex-wrap items-center gap-3"
            >
              <%!--
                The export re-runs under the same caps, so a capped answer
                exports capped: say so where the reader clicks, not only in
                a response header they will never see.
              --%>
              <span :if={@result.truncated} id="explore-export-truncated" class="text-warning">
                Export also stops at {Metric.delimit(@result.row_count)} rows. Narrow the window or group more broadly.
              </span>
              <a
                :if={export_allowed?(@scope, :export_aggregate)}
                id="explore-export"
                href={export_href(@result, false, @scope)}
                class="link link-hover"
              >
                Export CSV
              </a>
              <a
                :if={prose?(@result) and export_allowed?(@scope, :export_content)}
                id="explore-export-prose"
                href={export_href(@result, true, @scope)}
                class="link link-hover"
              >
                with prose
              </a>
            </span>
          </div>

          <div
            :if={@result.shape == :timeseries and @result.series != []}
            class="rounded-box border border-base-300 bg-base-100 p-3"
          >
            <Charts.line
              id="explore-chart"
              label={chart_label(@result)}
              series={@result.series}
              unit={hd(measure_columns(@result)).unit || :none}
            />
          </div>
          <div
            :if={@result.shape == :bar and @result.rows != []}
            class="rounded-box border border-base-300 bg-base-100 p-3"
          >
            <Charts.bar
              id="explore-chart"
              label={chart_label(@result)}
              rows={chart_parts(@result)}
              unit={hd(measure_columns(@result)).unit || :none}
            />
          </div>
          <div
            :if={@result.shape == :pie and @result.rows != []}
            class="rounded-box border border-base-300 bg-base-100 p-3"
          >
            <Charts.donut
              id="explore-chart"
              label={chart_label(@result)}
              rows={chart_parts(@result)}
              unit={hd(measure_columns(@result)).unit || :none}
            />
          </div>
          <div
            :if={@result.shape == :histogram and @result.rows != []}
            class="rounded-box border border-base-300 bg-base-100 p-3"
          >
            <Charts.histogram
              id="explore-chart"
              label={chart_label(@result)}
              rows={@result.rows}
              bins={@result.spec.bins || 20}
              unit={Enum.find(@result.columns, &(&1.name == "from")).unit || :none}
            />
          </div>
          <Charts.stat
            :if={@result.shape == :stat and @result.rows != []}
            id="explore-chart"
            columns={measure_columns(@result)}
            row={hd(@result.rows)}
          />

          <% drill = linked_drill(drill_builder(@scope.caller), @result) %>
          <%= if @result.rows == [] do %>
            <p id="explore-empty" class="text-sm text-base-content/60">No rows match.</p>
          <% else %>
            <p
              :if={is_nil(drill)}
              id="explore-drill-scope-note"
              class="text-sm text-base-content/60"
            >
              Row links need broader access.
              <.info label="About row links">
                Results reflect your project permissions. Detailed dashboards require broader access;
                refine this query to explore further.
              </.info>
            </p>
            <Charts.table
              id="explore-table"
              columns={display_columns(@result)}
              rows={@result.rows}
              drill={if drill, do: &drill.(@result, &1)}
            />
          <% end %>
        </section>

        <%!--
          Questions to start from. Rendered whether or not it is open — the
          panel holds a form and a saved list, and unrendering them would
          lose the name being typed the moment a query runs.
        --%>
        <section
          id="explore-library"
          phx-hook=".Recents"
          data-account-id={@current_scope.user.id}
          data-project-context={@scope.projects |> List.wrap() |> Enum.sort() |> Enum.join(",")}
          class="rounded-box border border-base-300 bg-base-100"
        >
          <button
            type="button"
            id="explore-library-toggle"
            phx-click="toggle_library"
            aria-expanded={to_string(@library_open)}
            class="flex w-full cursor-pointer items-center gap-2 px-4 py-3 text-left"
          >
            <.icon
              name={if @library_open, do: "hero-chevron-down", else: "hero-chevron-right"}
              class="size-4 shrink-0 text-base-content/50"
            />
            <span class="min-w-0">
              <span class="block text-sm font-semibold tracking-tight">Questions to start from</span>
              <span class="block text-xs text-base-content/60">
                Pick one, then take it apart. Or <.link navigate={~p"/ask"} class="link">ask in your own words</.link>.
              </span>
            </span>
          </button>

          <div class={["border-t border-base-300 p-4", !@library_open && "hidden"]}>
            <div class="grid gap-6 md:grid-cols-2 lg:grid-cols-3">
              <div :for={{group, starters} <- ExploreStarters.by_group()}>
                <h3 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/60">
                  {group}
                </h3>
                <ul class="flex flex-col gap-1">
                  <li :for={starter <- starters}>
                    <button
                      type="button"
                      id={"explore-starter-#{starter.id}"}
                      phx-click="starter"
                      phx-value-id={starter.id}
                      class="link link-hover text-left text-sm"
                    >
                      {starter.title}
                    </button>
                  </li>
                  <li :if={group == "Where the money goes" and activation_href(@reader)}>
                    <.link
                      id="explore-activation-costs"
                      navigate={activation_href(@reader)}
                      class="link link-hover text-left text-sm"
                    >
                      Skill and workflow activation costs
                    </.link>
                    <span class="block text-xs text-muted">Estimated loading content · 7d</span>
                  </li>
                  <li :if={group == "Who is doing what" and people_href(@reader)}>
                    <.link
                      id="explore-people"
                      navigate={people_href(@reader)}
                      class="link link-hover text-left text-sm"
                    >
                      People Explorer
                    </.link>
                    <span class="block text-xs text-muted">People, units and attributed spend · 7d</span>
                  </li>
                </ul>
              </div>

              <div>
                <h3 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/60">
                  Recent
                </h3>
                <ul id="explore-recents" class="flex flex-col gap-1">
                  <li :for={{recent, i} <- Enum.with_index(@recents)}>
                    <button
                      type="button"
                      phx-click="run_recent"
                      phx-value-index={i}
                      class="link link-hover text-left text-sm"
                    >
                      {recent["label"]}
                    </button>
                  </li>
                  <li :if={@recents == []} class="text-sm text-base-content/60">
                    Nothing yet — what you run is kept in this browser.
                  </li>
                </ul>
              </div>

              <div>
                <%!-- Saved questions, never "Saved": a saved view is a place (ADR-0217). --%>
                <h3
                  id="explore-saved-queries"
                  class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/60"
                >
                  Saved queries
                </h3>
                <form id="explore-save" phx-submit="save" class="mb-2 flex flex-col gap-2">
                  <div class="flex gap-2">
                    <input
                      id="explore-save-name"
                      name="name"
                      value={@save_name}
                      placeholder="name this question"
                      class="input input-sm input-bordered min-w-0 flex-1"
                      required
                    />
                    <button type="submit" class="btn btn-sm">Save</button>
                  </div>
                  <label for="explore-save-audience" class="text-xs">Visible to</label>
                  <IxwayWeb.CoreComponents.native_picker
                    id="explore-save-audience"
                    name="audience"
                    class="select select-sm select-bordered"
                  >
                    <option value="private">Only me</option>
                    <option :for={project <- @share_projects} value={project.id}>
                      {project.name}
                    </option>
                  </IxwayWeb.CoreComponents.native_picker>
                  <p class="text-xs text-base-content/60">
                    Sharing includes the definition. Each viewer uses their own permissions to run it.
                  </p>
                </form>
                <ul id="explore-saved" class="flex flex-col gap-1 text-sm">
                  <li :for={q <- @saved} id={"saved-#{q.id}"} class="flex items-center gap-2">
                    <button
                      type="button"
                      phx-click="load"
                      phx-value-id={q.id}
                      class="link link-hover min-w-0 flex-1 truncate text-left"
                    >
                      {q.name}
                    </button>
                    <span class="badge badge-ghost badge-xs">{q.shape}</span>
                    <span :if={q.shared} class="badge badge-ghost badge-xs">shared</span>
                    <button
                      type="button"
                      phx-click="pin"
                      phx-value-id={q.id}
                      phx-value-pinned={to_string(not q.pinned)}
                      class={["btn btn-ghost btn-xs", q.pinned && "text-primary-text"]}
                      aria-label={
                        if(q.pinned, do: "unpin #{q.name}", else: "pin #{q.name} to the overview")
                      }
                    >
                      {if q.pinned, do: "pinned", else: "pin"}
                    </button>
                    <button
                      :if={q.owner_id == @current_scope.user.id}
                      type="button"
                      phx-click="delete_saved"
                      phx-value-id={q.id}
                      class="btn btn-ghost btn-xs"
                      aria-label={"delete #{q.name}"}
                    >
                      delete
                    </button>
                  </li>
                  <li :if={@saved == []} class="text-base-content/60">Nothing saved yet.</li>
                </ul>
              </div>
            </div>
          </div>

          <script :type={Phoenix.LiveView.ColocatedHook} name=".Recents">
            const PREFIX = "ixway.explore.recents.v2:"
            const LIMIT = 8

            export default {
              mounted() {
                this.account = this.el.dataset.accountId
                this.key = `${PREFIX}${this.account}:${this.el.dataset.projectContext}`
                try {
                  localStorage.removeItem("ixway.explore.recents")
                  for (const key of Object.keys(sessionStorage)) {
                    if (key.startsWith(PREFIX) && !key.startsWith(`${PREFIX}${this.account}:`)) {
                      sessionStorage.removeItem(key)
                    }
                  }
                } catch (e) {}
                this.pushEvent("recents", {items: this.read()})
                this.handleEvent("explore:recent", entry => {
                  const kept = [entry, ...this.read().filter(e => e.label !== entry.label)]
                  const items = kept.slice(0, LIMIT)
                  try { sessionStorage.setItem(this.key, JSON.stringify(items)) } catch (e) {}
                  this.pushEvent("recents", {items})
                })
              },
              updated() {
                const key = `${PREFIX}${this.el.dataset.accountId}:${this.el.dataset.projectContext}`
                if (key !== this.key) {
                  try { sessionStorage.removeItem(this.key) } catch (e) {}
                  this.key = key
                  this.pushEvent("recents", {items: this.read()})
                }
              },
              read() {
                try {
                  const raw = sessionStorage.getItem(this.key)
                  const items = raw ? JSON.parse(raw) : []
                  return Array.isArray(items) ? items : []
                } catch (e) { return [] }
              }
            }
          </script>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
