defmodule IxwayWeb.FilterComponents do
  @moduledoc """
  The filter bar, the window picker and the scope banner every
  filter-bearing dashboard renders from one `%Ixway.Query.Filter{}`.

  Grown from the request filter form `/requests` and a session's request
  table each once drew for themselves (both draw this bar now); that form's
  decisions carry over unchanged: common controls stay visible in aligned columns and advanced controls
  remain mounted inside a disclosure with an active count; typed inputs
  `phx-debounce="300"`, while Erabi choices are immediate. Native form fields
  keep the filter codec's names and values; the clear button keeps its
  space when it is inert. Controls inherit Telemetry (ADR-0016).

  A page passes its `dims` and `opts` — the same values it hands
  `IxwayWeb.Filters.parse/3` — and the bar draws a control for every dim
  whose model field declares one. Dims with no control (`control: :none`)
  are still applied and still show as chips in the banner; the bar carries
  every clause its controls do not own as hidden inputs, so a `phx-change`
  posts the whole filter and a chip that arrived by link survives the next
  keystroke.

  Values render as prose, never as the token they are stored as
  (`IxwayWeb.Terms`): a control offers "Pull request" and posts
  `pull_request`. Where the values are a closed axis the taxonomy defines,
  each option carries its definition — as the option's `title`, which is
  the only tip that reaches inside a native select popup, and in full in the
  ⓘ glossary beside the label, which is the path that works in every
  browser. The ⓘ is decided by the field, not by filter state, so it costs
  the bar no reflow when a filter is applied.

  `<.scope_banner>` is R4's one banner: a removable chip per active clause
  value (✕ patches the URL without it), an *ignored* chip for every entry
  in `filter.invalid` (R5 — never dropped silently), and, when `via` names
  a nav id, a single `← Origin` link back with the same window.

  `<.filter_popover>` is the same form as the bar for a page that is
  *composing* a question rather than narrowing a fixed one — the window
  inline, a chip per active clause, and every control behind one button.
  `<.filter_chips>` is the chips on their own, with an event on each ✕
  instead of a patch, for a page whose filter lives in assigns rather than
  in the URL. Both are `/explore`'s; every dashboard still draws the bar.
  """

  use Phoenix.Component

  import IxwayWeb.CoreComponents, only: [icon: 1]
  import IxwayWeb.DashboardComponents, only: [dom_id: 1, info: 1]

  alias Ixway.Query.{Filter, Model, Text}
  alias IxwayWeb.Filters
  alias IxwayWeb.Terms
  alias Plug.Conn.Query

  @default_presets [:hour, :day, :week, :month]

  @primary_profiles %{
    requests: [:model, :backend, :status, :outcome, :routing_outcome, :principal, :org_unit],
    sessions: [:archetype, :outcome, :work_repository, :principal, :org_unit],
    turns: [:activity, :kind, :model, :backend, :principal, :org_unit],
    outputs: [:kind, :repository, :principal, :org_unit],
    runs: [:environment, :release, :outcome]
  }

  attr :id, :string, default: "filters"
  # Control ids are prefixed separately from the form's own id so two pages
  # get distinct handles without either inheriting a name from the other.
  attr :prefix, :string, default: "filter"
  attr :dims, :list, required: true

  attr :primary, :list,
    default: nil,
    doc:
      "ordered visible dimensions for this page; nil uses the entity profile, [] puts all controls in Advanced"

  attr :filter, Filter, required: true

  attr :opts, :list,
    required: true,
    doc: "the page's filter opts (entity, default_window, defaults)"

  attr :options, :map, default: %{}, doc: "field name => option list, resolved once at mount"

  attr :presets, :list,
    default: nil,
    doc:
      "the space's window presets (`Filters.gateway_presets/0`, `org_presets/0`, `money_presets/0`, `list_presets/0`); nil for `list_presets/0`"

  attr :event, :string, default: "filter"
  attr :clear_event, :string, default: "clear"

  attr :counts, :map,
    default: %{},
    doc:
      "field name => %{value => count}: window-scoped facet counts a control shows beside each value (`Ixway.Observe.Ledger.facet_counts/2`)"

  attr :controls, :map,
    default: %{},
    doc:
      "field name => control (`:select`): a control this page draws for a field the model declares without one, from an option list the page supplies in `options`"

  slot :field, doc: "Report-specific filter controls"
  attr :extra_active, :boolean, default: false

  @doc """
  The filter form. Emits `event` with every control's value on change.
  """
  @spec filter_bar(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def filter_bar(assigns) do
    entity = Keyword.fetch!(assigns.opts, :entity)
    params = Filters.control_params(assigns.filter, assigns.opts)

    controls =
      assigns.dims
      |> Enum.reject(&(&1 == :window))
      |> Enum.map(&Model.field(entity, &1))
      |> Enum.map(&%{&1 | control: Map.get(assigns.controls, &1.name, &1.control)})
      |> Enum.reject(&(&1.control == :none))
      |> Enum.uniq_by(&control_key/1)

    primary_keys =
      (assigns.primary || Map.get(@primary_profiles, entity, []))
      |> Enum.filter(&(&1 in assigns.dims))
      |> Enum.map(&control_key(Model.field(entity, &1)))
      |> Enum.uniq()

    primary =
      Enum.flat_map(primary_keys, fn key -> Enum.filter(controls, &(control_key(&1) == key)) end)

    advanced = Enum.reject(controls, &(control_key(&1) in primary_keys))

    advanced_active =
      Enum.count(advanced, fn field ->
        Enum.any?(owned_params(field), fn key -> Map.get(params, key) not in [nil, "", []] end)
      end)

    owned =
      controls
      |> Enum.flat_map(&owned_params/1)
      |> then(&if(:window in assigns.dims, do: ["window", "from", "to"] ++ &1, else: &1))

    assigns =
      assigns
      |> assign(:params, params)
      |> assign(:controls, primary)
      |> assign(:advanced_controls, advanced)
      |> assign(:advanced_active, advanced_active)
      |> assign(:hidden, hidden_inputs(params, owned))
      |> assign(:window?, :window in assigns.dims)
      |> assign(:presets, assigns.presets || @default_presets)
      |> assign(
        :narrowed?,
        assigns.extra_active or Filters.narrowed?(assigns.filter, assigns.opts)
      )

    ~H"""
    <form
      id={@id}
      phx-change={@event}
      class="ix-filter-bar flex flex-wrap items-end gap-x-2 gap-y-1.5 rounded-box border border-base-300 bg-base-100 px-3 py-2"
    >
      <div :if={@window?} class="ix-filter-window min-w-0">
        <.window_picker prefix={@prefix} filter={@filter} presets={@presets} />
      </div>

      <%!--
        The controls and Clear wrap as one block, sized by how many controls
        it holds, so it sits beside the window only when all of it fits
        there (`app.css`).
      --%>
      <div
        class="ix-filter-controls"
        style={"--ix-filter-controls: #{length(@controls) + length(@field)}"}
      >
        <div :if={@field != [] or @controls != []} class="ix-filter-grid">
          {render_slot(@field)}
          <%= for field <- @controls do %>
            <.control
              field={field}
              prefix={@prefix}
              params={@params}
              options={@options}
              counts={@counts}
              layout={:stacked}
            />
          <% end %>
        </div>

        <%!--
        `invisible` rather than `:if` — the button keeps its space, so the bar
        does not resize the moment a filter is applied.
      --%>
        <button
          id={"#{@prefix}-clear"}
          type="button"
          phx-click={@clear_event}
          disabled={!@narrowed?}
          class={["ix-filter-clear btn btn-ghost btn-sm", !@narrowed? && "invisible"]}
        >
          Clear
        </button>
      </div>

      <details
        :if={@advanced_controls != []}
        id={"#{@prefix}-advanced"}
        class="border-t border-base-300"
      >
        <summary class="w-fit cursor-pointer py-1 text-sm text-muted">
          Advanced filters
          <span :if={@advanced_active > 0} class="badge badge-sm badge-outline ml-1">{@advanced_active} active</span>
        </summary>
        <div class="ix-filter-grid py-1">
          <.control
            :for={field <- @advanced_controls}
            field={field}
            prefix={@prefix}
            params={@params}
            options={@options}
            counts={@counts}
            layout={:stacked}
          />
        </div>
      </details>

      <input :for={{name, value} <- @hidden} type="hidden" name={name} value={value} />
    </form>
    """
  end

  attr :id, :string, default: "filters"
  attr :prefix, :string, default: "filter"
  attr :dims, :list, required: true
  attr :filter, Filter, required: true

  attr :opts, :list,
    required: true,
    doc: "the page's filter opts (entity, default_window, defaults)"

  attr :options, :map, default: %{}, doc: "field name => option list, resolved once at mount"
  attr :presets, :list, default: nil, doc: "the window presets to offer; nil for the default four"
  attr :event, :string, default: "filter"
  attr :clear_event, :string, default: "clear"
  attr :remove_event, :string, default: "drop_filter"
  attr :window_event, :string, default: "drop_window"

  attr :compound_event, :string,
    default: "drop_node",
    doc: "removes a condition the controls cannot draw, by its position in `Filter.compound/1`"

  attr :counts, :map, default: %{}
  attr :open, :boolean, default: false, doc: "whether the control panel is showing"
  attr :more, :boolean, default: false, doc: "whether the panel's second half is showing"
  attr :toggle_event, :string, default: "toggle_panel"
  attr :more_event, :string, default: "toggle_more_fields"

  @doc """
  The same form as `filter_bar/1`, folded into two lines of a sentence: an
  `over` row that is the window picker, and a `where` row that is a chip per
  active clause and one button that opens every control.

  `filter_bar/1` draws forty controls at once because a dashboard's reader
  arrives knowing which one they want. `/explore`'s reader is composing a
  question and does not, so the same controls read better as *what is
  currently narrowed*, plus a way in — and the bar's rules still hold under
  it. The controls live inside this form even while the panel is shut,
  which is what keeps `hidden_inputs/2`'s round-trip honest: a hidden
  element still posts its value, so a clause that arrived by link survives
  the next keystroke exactly as it does in the bar.

  ## Why the caller owns `open`

  This panel contains pickers, and it shipped once as a daisyUI
  `dropdown`, which shows itself on `:focus-within`. That suits a few lines
  of text with nothing to focus, and is the wrong one here: opening a native select's
  popup takes focus out of the panel, so the panel closed the instant you
  tried to use it, taking the select with it. Every `phx-change` this form
  fires is a second way to lose it.

  So the state is the caller's, and the panel is an inline disclosure
  rather than a floating menu: hidden by class, in flow, no `:focus-within`
  and nothing to clip it. `<details open>` would not do either: `app.js`
  leaves a disclosure's open state to the reader, so the caller could open
  the panel but never close it when another one opens.
  """
  @spec filter_popover(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def filter_popover(assigns) do
    entity = Keyword.fetch!(assigns.opts, :entity)
    params = Filters.control_params(assigns.filter, assigns.opts)

    fields =
      if(assigns.open, do: assigns.dims, else: [])
      |> Enum.reject(&(&1 == :window))
      |> Enum.map(&Model.field(entity, &1))
      |> Enum.map(&offerable/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(&control_key/1)

    # Three groups, because they answer three different questions: the
    # ones a reader reaches for, the rest of this entity's own columns,
    # and what its `:one` joins reach. Only the first is drawn unasked —
    # forty controls would bury `backend` and `model` among them.
    {joined, own} = Enum.split_with(fields, &String.contains?(Atom.to_string(&1.name), "."))
    {primary, more} = Enum.split_with(own, &(Model.field(entity, &1.name).control != :none))

    # The second half is *not rendered* while it is folded away, and that
    # is safe for the one reason the bar's hidden inputs exist: `owned` is
    # what the drawn controls post, and every encoded param outside it
    # rides as a hidden input instead. A clause set here and then folded
    # away therefore survives the next keystroke without its control.
    #
    # It has to be this way round. Drawn-but-hidden, the panel was 61KB of
    # a 121KB page against an empty database — seventy-eight controls, and
    # the roster, the key list and the model list rendered twice each,
    # once for the entity's own field and once for the same field through
    # a join. Against a real one it is far worse, and every byte of it is
    # in the first payload of a page most readers never open it on.
    drawn = if assigns.more, do: primary ++ more ++ joined, else: primary

    owned =
      drawn
      |> Enum.flat_map(&owned_params/1)
      |> then(&if(:window in assigns.dims, do: ["window", "from", "to"] ++ &1, else: &1))

    assigns =
      assigns
      |> assign(:params, params)
      |> assign(:controls, primary)
      |> assign(:more_controls, more)
      |> assign(:joined_controls, joined)
      |> assign(:more_count, length(more) + length(joined))
      |> assign(:entity, entity)
      |> assign(:hidden, hidden_inputs(params, owned))
      |> assign(:window?, :window in assigns.dims)
      |> assign(:presets, assigns.presets || @default_presets)
      |> assign(
        :narrowed?,
        Filters.narrowed?(assigns.filter, assigns.opts) or Filter.compound(assigns.filter) != []
      )
      |> assign(
        :clause_count,
        length(Filter.clauses(assigns.filter)) + length(Filter.compound(assigns.filter))
      )

    ~H"""
    <form id={@id} phx-change={@event} class="flex flex-col gap-2">
      <div :if={@window?} class="grid gap-2 sm:grid-cols-[3rem_minmax(0,1fr)] sm:items-baseline">
        <span class="text-sm text-base-content/60">over</span>
        <.window_picker prefix={@prefix} filter={@filter} presets={@presets} label={nil} />
      </div>

      <div class="flex flex-wrap items-center gap-2">
        <span class="w-12 shrink-0 text-sm text-base-content/60">where</span>

        <span :if={@clause_count == 0} class="text-sm text-base-content/60">
          everything
        </span>

        <.filter_chips
          id={"#{@prefix}-chips"}
          filter={@filter}
          opts={@opts}
          options={@options}
          remove_event={@remove_event}
          window_event={@window_event}
          compound_event={@compound_event}
        />

        <button
          id={"#{@prefix}-add"}
          type="button"
          phx-click={@toggle_event}
          phx-value-panel="filters"
          aria-expanded={to_string(@open)}
          aria-controls={"#{@prefix}-panel"}
          class={[
            "btn btn-xs gap-1 border border-dashed border-base-300",
            if(@open, do: "btn-active", else: "btn-ghost")
          ]}
        >
          <.icon name={if @open, do: "hero-minus", else: "hero-plus"} class="size-3" />
          {if @open, do: "done", else: "add filter"}
        </button>

        <button
          id={"#{@prefix}-clear"}
          type="button"
          phx-click={@clear_event}
          disabled={!@narrowed?}
          class={["btn btn-ghost btn-xs ml-auto", !@narrowed? && "invisible"]}
        >
          Clear
        </button>
      </div>

      <%!-- Folded controls are carried by the form's hidden inputs. --%>
      <div
        id={"#{@prefix}-panel"}
        phx-window-keydown={@open && @toggle_event}
        phx-key="Escape"
        phx-value-panel="filters"
        class={[
          "max-h-96 overflow-y-auto rounded-box border border-base-300 bg-base-200 p-4",
          !@open && "hidden"
        ]}
      >
        <div :if={@open}>
          <p class="mb-3 border-b border-base-300 pb-2 text-xs text-base-content/70">
            Narrow the rows the question runs over. Every control here applies as you set it.
          </p>
          <div class="flex flex-wrap items-center gap-x-6 gap-y-3">
            <.control
              :for={field <- @controls}
              field={field}
              prefix={@prefix}
              params={@params}
              options={@options}
              counts={@counts}
              layout={:stacked}
            />
          </div>

          <button
            :if={@more_controls != [] or @joined_controls != []}
            id={"#{@prefix}-more"}
            type="button"
            phx-click={@more_event}
            aria-expanded={to_string(@more)}
            class="btn btn-ghost btn-xs mt-3 gap-1"
          >
            <.icon
              name={if @more, do: "hero-chevron-down", else: "hero-chevron-right"}
              class="size-3"
            />
            {if @more,
              do: "fewer fields",
              else: "#{@more_count} more fields, including related records"}
          </button>

          <div :if={@more} id={"#{@prefix}-more-fields"} class="mt-3">
            <div :if={@more_controls != []}>
              <h4 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/70">
                The rest of {@entity}
              </h4>
              <div class="flex flex-wrap items-center gap-x-6 gap-y-3">
                <.control
                  :for={field <- @more_controls}
                  field={field}
                  prefix={@prefix}
                  params={@params}
                  options={@options}
                  counts={@counts}
                  layout={:stacked}
                />
              </div>
            </div>

            <div :if={@joined_controls != []} class="mt-4">
              <h4 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/70">
                From a related record
              </h4>
              <p class="mb-2 text-xs text-base-content/70">
                Reached through this entity's one-to-one joins, so an aggregate still counts each
                row once. A join to the many side is refused rather than silently multiplying rows.
              </p>
              <div class="flex flex-wrap items-center gap-x-6 gap-y-3">
                <.control
                  :for={field <- @joined_controls}
                  field={field}
                  prefix={@prefix}
                  params={@params}
                  options={@options}
                  counts={@counts}
                  layout={:stacked}
                />
              </div>
            </div>
          </div>
        </div>
      </div>

      <input :for={{name, value} <- @hidden} type="hidden" name={name} value={value} />
    </form>
    """
  end

  attr :id, :string, default: "filter-chips"
  attr :filter, Filter, required: true
  attr :opts, :list, required: true
  attr :options, :map, default: %{}
  attr :remove_event, :string, default: "drop_filter"
  attr :window_event, :string, default: "drop_window"
  attr :compound_event, :string, default: "drop_node"

  @doc """
  The active clauses as chips whose ✕ is an event rather than a link.

  `scope_banner/1` draws the same labels — through the same
  `IxwayWeb.Filters.chip_label/4` — for pages that keep their filter in the
  URL and can patch it away. A page that keeps its filter in assigns cannot,
  so a ✕ here names its clause by position in `Ixway.Query.Filter.clauses/1`
  and the LiveView removes it with `Filter.without_value/3` or
  `Filter.drop/2`. Naming the position rather than the value is deliberate:
  a decimal, a timestamp and a list all survive the trip, because none of
  them takes one.

  A condition no control can draw — an `or`, or a `not` over a branch,
  which arrives by spec or from the text box (`Filter.compound/1`) — is a
  chip too, labelled with its text form (`Ixway.Query.Text.condition_text/1`)
  and removed whole by `compound_event` with its position. Leaving it off
  the row would hide a narrowing the answer is still under, which is R5's
  rule broken the quiet way.
  """
  @spec filter_chips(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def filter_chips(assigns) do
    entity = Keyword.fetch!(assigns.opts, :entity)

    chips =
      assigns.filter
      |> Filter.clauses()
      |> Enum.with_index()
      |> Enum.flat_map(fn {leaf, index} -> event_chips(leaf, index, entity, assigns.options) end)

    nodes =
      assigns.filter
      |> Filter.compound()
      |> Enum.with_index()
      |> Enum.map(fn {node, index} ->
        %{id: "#{assigns.id}-node-#{index}", label: Text.condition_text(node), index: index}
      end)

    assigns =
      assigns
      |> assign(:chips, chips)
      |> assign(:nodes, nodes)
      |> assign(:absolute_range, absolute_range(assigns.filter))

    ~H"""
    <span id={@id} class="contents">
      <span
        :if={@absolute_range}
        id={"#{@id}-window"}
        class="ix-chip"
      >
        <.icon name="hero-clock" class="size-3" />
        {@absolute_range}
        <button
          type="button"
          phx-click={@window_event}
          aria-label="Remove the time range"
          class="ix-chip-x ml-0.5 cursor-pointer hover:text-error"
        >
          ✕
        </button>
      </span>

      <span :for={chip <- @chips} id={chip.id} class="ix-chip">
        <.icon name="hero-funnel" class="size-3" />
        {chip.label}
        <button
          type="button"
          phx-click={@remove_event}
          phx-value-clause={chip.clause}
          phx-value-member={chip.member}
          aria-label={"Remove " <> chip.label}
          class="ix-chip-x ml-0.5 cursor-pointer hover:text-error"
        >
          ✕
        </button>
      </span>

      <span
        :for={node <- @nodes}
        id={node.id}
        title="A condition these controls cannot draw; edit it as text, or remove it whole"
        class="ix-chip h-auto py-1 font-mono"
      >
        <.icon name="hero-funnel" class="size-3" />
        {node.label}
        <button
          type="button"
          phx-click={@compound_event}
          phx-value-node={node.index}
          aria-label={"Remove " <> node.label}
          class="ix-chip-x ml-0.5 cursor-pointer hover:text-error"
        >
          ✕
        </button>
      </span>
    </span>
    """
  end

  defp event_chips({field_name, op, values}, index, entity, options) when op in [:in, :nin] do
    field = Model.field(entity, field_name)
    labels = Map.get(options, field_name, [])

    values
    |> Enum.with_index()
    |> Enum.map(fn {value, member} ->
      %{
        id: chip_id(field_name, value),
        label: Filters.chip_label(field, op, value, labels),
        clause: index,
        member: member
      }
    end)
  end

  defp event_chips({field_name, op, value}, index, entity, options) do
    field = Model.field(entity, field_name)

    [
      %{
        id: chip_id(field_name, value),
        label: Filters.chip_label(field, op, value, Map.get(options, field_name, [])),
        clause: index,
        member: nil
      }
    ]
  end

  # A preset is the picker's own business and needs no chip; an absolute
  # range arrived by link and is worth one the reader can take off.
  defp absolute_range(%Filter{time_range: %{window: nil}} = filter),
    do: filter |> Filters.window_label() |> capitalize_first()

  defp absolute_range(%Filter{}), do: nil

  @doc """
  A field with a control the caller can draw, or `nil` for one nothing can.

  `control: :none` means *the dashboards' fixed bar does not draw this* —
  the right call for a bar that renders every control unconditionally at a
  fixed width, and the wrong one for a panel opened on purpose. The field
  still has a type, an operator set and a column, and the planner will
  filter on it; `/explore` was offering thirty such fields in its `by`
  picker (which asks only `groupable?/1`) while refusing to filter on any
  of them, which is a page saying two things about one column.

  So a control is chosen from the type. `:prose` returns `nil` — a prose
  filter is a `contains` scan the planner gates behind `prose_visible`,
  and offering it beside forty exact ones would misread as one of them.
  """
  @spec offerable(field :: Model.Field.t()) :: Model.Field.t() | nil
  def offerable(%Model.Field{control: :none, type: :prose}), do: nil

  def offerable(%Model.Field{control: :none} = field),
    do: %{field | control: control_for(field.type)}

  def offerable(%Model.Field{} = field), do: field

  defp control_for(:boolean), do: :boolean
  defp control_for(:timestamp), do: :datetime_range
  defp control_for(type) when type in [:integer, :decimal], do: :range
  defp control_for(:enum), do: :select
  defp control_for(_string_or_uuid), do: :text

  # The two cost fields draw one control between them.
  defp control_key(%{control: :cost}), do: :cost
  defp control_key(field), do: field.name

  defp owned_params(%{control: :cost}), do: ["cost", "cost_min", "cost_max"]

  defp owned_params(%{control: control} = field) when control in [:range, :datetime_range],
    do: [Filters.url_name(field.name) <> "_min", Filters.url_name(field.name) <> "_max"]

  defp owned_params(field), do: [Filters.url_name(field.name)]

  # Every encoded param no control owns, flattened to `name=value` pairs the
  # way Plug will read them back (`not[class][]`).
  defp hidden_inputs(params, owned) do
    params
    |> Map.drop(owned)
    |> Query.encode()
    |> String.split("&", trim: true)
    |> Enum.map(fn pair ->
      [name, value] = pair |> String.split("=", parts: 2) |> Enum.map(&URI.decode_www_form/1)
      {name, value}
    end)
  end

  attr :field, Model.Field, required: true
  attr :prefix, :string, required: true
  attr :params, :map, required: true
  attr :options, :map, required: true
  attr :counts, :map, default: %{}

  attr :layout, :atom,
    default: :inline,
    values: [:inline, :stacked],
    doc: "`:inline` puts the label beside the control, `:stacked` above it"

  # Erabi owns the multi-select interaction; the native field keeps the
  # filter codec's names and preserves values supplied through a shared URL.
  defp control(%{field: %{control: type}} = assigns) when type in [:select, :chips, :boolean] do
    assigns = assign_name(assigns)

    assigns =
      assign(assigns, choices: filter_choices(assigns), selected: selected_values(assigns))

    ~H"""
    <div class={wrapper_class(@layout)}>
      <.control_label field={@field} for={@control_id} />
      <input type="hidden" name={@name <> "[]"} value="" />
      <IxwayWeb.CoreComponents.native_picker
        id={@control_id}
        name={@name <> "[]"}
        multiple
        aria-label={@field.label}
        class="select select-sm w-44"
      >
        <option value="" selected={@selected == []}>any</option>
        <option
          :for={{value, label, definition} <- @choices}
          value={value}
          data-hint={definition}
          title={definition}
          selected={value in @selected}
        >
          {label}
        </option>
      </IxwayWeb.CoreComponents.native_picker>
    </div>
    """
  end

  defp control(%{field: %{control: :text}} = assigns) do
    assigns = assign_name(assigns)

    ~H"""
    <div class={wrapper_class(@layout)}>
      <.control_label field={@field} for={@control_id} />
      <input
        id={@control_id}
        type="text"
        name={@name}
        value={@current}
        placeholder="any"
        phx-debounce="300"
        class="input input-sm input-bordered w-44"
      />
    </div>
    """
  end

  defp control(%{field: %{control: :range}} = assigns) do
    assigns = assign_name(assigns)

    ~H"""
    <div class={wrapper_class(@layout)}>
      <.control_label field={@field} for={@control_id <> "-min"} />
      <div class="join">
        <input
          id={@control_id <> "-min"}
          type="number"
          name={@name <> "_min"}
          value={@params[@name <> "_min"]}
          placeholder="min"
          aria-label={"#{@field.label}, minimum"}
          phx-debounce="300"
          class="input input-sm input-bordered join-item w-24"
        />
        <input
          id={@control_id <> "-max"}
          type="number"
          name={@name <> "_max"}
          value={@params[@name <> "_max"]}
          placeholder="max"
          aria-label={"#{@field.label}, maximum"}
          phx-debounce="300"
          class="input input-sm input-bordered join-item w-24"
        />
      </div>
    </div>
    """
  end

  # A bound pair over timestamps. The same `_min`/`_max` params as `:range`
  # — `bound_clauses/1` is type-generic — over the picker `Filter`'s
  # `cast_timestamp/1` already reads: it accepts the zoneless, secondless
  # string a `datetime-local` posts and reads it as UTC.
  defp control(%{field: %{control: :datetime_range}} = assigns) do
    assigns = assign_name(assigns)

    ~H"""
    <div class={wrapper_class(@layout)}>
      <.control_label field={@field} for={@control_id <> "-min"} />
      <div class="ix-date-range flex flex-wrap gap-2">
        <IxwayWeb.CoreComponents.calendar_input
          id={@control_id <> "-min"}
          type="datetime-local"
          name={@name <> "_min"}
          value={@params[@name <> "_min"]}
          phx-debounce="300"
          title="From (UTC)"
          aria-label={"#{@field.label}, from (UTC)"}
          class="max-w-full"
        />
        <IxwayWeb.CoreComponents.calendar_input
          id={@control_id <> "-max"}
          type="datetime-local"
          name={@name <> "_max"}
          value={@params[@name <> "_max"]}
          phx-debounce="300"
          title="To (UTC)"
          aria-label={"#{@field.label}, to (UTC)"}
          class="max-w-full"
        />
      </div>
    </div>
    """
  end

  # Cost chooses the interpretation of one constraint: any, unpriced, or a dollar range.
  defp control(%{field: %{control: :cost}} = assigns) do
    params = assigns.params
    mode = params["cost"] || if(params["cost_min"] || params["cost_max"], do: "priced")
    assigns = assign(assigns, :mode, mode)

    ~H"""
    <div class={["ix-cost-filter", wrapper_class(@layout)]}>
      <.control_label field={@field} text="Cost" for={"#{@prefix}-cost"} />
      <IxwayWeb.CoreComponents.native_picker
        id={"#{@prefix}-cost"}
        name="cost"
        class="select select-sm select-bordered w-32 cursor-pointer"
      >
        <option value="" selected={is_nil(@mode)}>any</option>
        <option value="unpriced" selected={@mode == "unpriced"}>unpriced</option>
        <option value="priced" selected={@mode == "priced"}>range</option>
      </IxwayWeb.CoreComponents.native_picker>
      <div :if={@mode == "priced"} class="join">
        <input
          id={"#{@prefix}-cost-min"}
          type="number"
          name="cost_min"
          step="0.0001"
          min="0"
          value={@params["cost_min"]}
          placeholder="min $"
          aria-label="Cost, minimum ($)"
          phx-debounce="300"
          class="input input-sm input-bordered join-item w-24"
        />
        <input
          id={"#{@prefix}-cost-max"}
          type="number"
          name="cost_max"
          step="0.0001"
          min="0"
          value={@params["cost_max"]}
          placeholder="max $"
          aria-label="Cost, maximum ($)"
          phx-debounce="300"
          class="input input-sm input-bordered join-item w-24"
        />
      </div>
    </div>
    """
  end

  # The bar is a row of controls a reader scans left to right, so its label
  # sits beside its control. A panel is a *field* of them — sixty-six on
  # `requests` — and there a beside-label loses: it is small, grey, and
  # competing with a 10rem select for the same line, which reads as a wall
  # of boxes all saying "any" with no way to tell what any of them asks.
  defp wrapper_class(:inline), do: "flex items-center gap-2"
  defp wrapper_class(:stacked), do: "flex flex-col items-start gap-1"

  defp filter_choices(%{field: %{type: :boolean}}),
    do: [{"true", "yes", nil}, {"false", "no", nil}]

  defp filter_choices(assigns), do: choices(assigns)

  defp selected_values(%{field: %{type: :boolean}, current: "*"}), do: ["true", "false"]
  defp selected_values(assigns), do: List.wrap(assigns.current)

  defp assign_name(assigns) do
    name = Filters.url_name(assigns.field.name)

    assigns
    |> assign(:name, name)
    |> assign(:control_id, "#{assigns.prefix}-#{name}")
    |> assign(:current, assigns.params[name])
  end

  # The declared options plus whatever the current filter names — a value
  # that arrived by link keeps its chip even when no option list carries it.
  # Every choice is a `{value, label}` pair; a bare option labels itself.
  # A facet count, where the page supplies one, rides on the label as
  # "value (n)" — the value posted stays bare.
  defp choices(assigns) do
    declared = Map.get(assigns.options, assigns.field.name, [])
    current = assigns.params[Filters.url_name(assigns.field.name)] |> List.wrap()
    counts = Map.get(assigns[:counts] || %{}, assigns.field.name, %{})
    axis = Terms.axis(assigns.field)

    (declared ++ current)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(fn
      {value, label} -> {value, label}
      value -> {value, Filters.option_label(declared, value)}
    end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.map(fn {value, label} ->
      label =
        case Map.get(counts, value) do
          nil -> label
          count -> "#{label} (#{count})"
        end

      {value, label, Terms.definition(axis, value)}
    end)
  end

  attr :field, Model.Field, required: true
  attr :text, :string, default: nil, doc: "the label to draw, when it is not the field's own"

  attr :for, :string,
    default: nil,
    doc: "the id of the control this names; nil for a group, which points at `id` instead"

  attr :id, :string, default: nil, doc: "for a group's `aria-labelledby`"

  # A control's name, with the two things a reader needs to use it: the
  # field's own description on a delayed hover (`data-tip`, the shared top-layer
  # tip in `assets/js/popovers.js`), and — for a field whose values are a
  # closed axis the taxonomy defines — a glossary behind an (i).
  #
  # The glossary is `DashboardComponents.info/1`, so it opens on hover, focus
  # and tap, closes when the reader moves on, and renders in the top layer: a
  # filter bar inside a panel no longer cuts it off. Its open state is the
  # browser's popover state, which a patch from the `phx-change` that fires on
  # every keystroke in the bar beside it leaves alone.
  #
  # The name is a real `<label for>` wherever one control owns it, so a
  # screen reader announces "Model, combo box" rather than an unnamed select
  # beside some text, and a click on the word focuses the control. A group
  # (the chips) has no single control to point at; it gets a plain element
  # with an `id` its `role="group"` names itself by.
  defp control_label(assigns) do
    assigns =
      assigns
      |> assign(:glossary, Terms.glossary(Terms.axis(assigns.field)))
      |> assign(:name_class, [
        "text-xs font-medium text-base-content/60",
        assigns.field.description not in [nil, ""] && "cursor-help"
      ])

    ~H"""
    <span class="flex shrink-0 items-center gap-0.5">
      <label :if={@for} for={@for} id={@id} class={@name_class} data-tip={@field.description}>
        {@text || @field.label}
      </label>
      <span :if={!@for} id={@id} class={@name_class} data-tip={@field.description}>
        {@text || @field.label}
      </span>

      <.info
        :if={@glossary != []}
        id={"#{@for || @id}-glossary"}
        label={"What each #{@field.label} value means"}
        align={:end}
        class="ix-glossary"
      >
        <span tabindex="0" class="ix-glossary-body">
          <span class="mb-2 block border-b border-base-300 pb-2 text-xs text-base-content/60">
            {@field.description}
          </span>
          <dl class="space-y-1.5">
            <div :for={{label, definition} <- @glossary}>
              <dt class="text-xs font-medium">{label}</dt>
              <dd class="text-xs leading-snug text-base-content/60">{definition}</dd>
            </div>
          </dl>
        </span>
      </.info>
    </span>
    """
  end

  attr :prefix, :string, default: "filter"
  attr :filter, Filter, required: true

  attr :presets, :list,
    default: @default_presets,
    doc:
      "the space's set (`Filters.gateway_presets/0`, `org_presets/0`, `money_presets/0`, `list_presets/0`); `:calendar_month` draws the month field"

  attr :label, :any,
    default: "Window",
    doc: "the leading label; `nil` where the caller has already said the word"

  @doc """
  Preset buttons plus an absolute range, as one set of inputs for the
  enclosing `phx-change` form. Presets are radios drawn as a daisyUI button
  group; the range is two `datetime-local` inputs, debounced. Which of the
  two wins on a change is `IxwayWeb.Filters.to_params/3`'s `_target` rule.

  The window the filter carries is always shown: the picker offers
  `Filters.presets_with(presets, filter)`, so a saved view or link over a
  window outside the page's set (90d, All, a calendar month) keeps a
  checked button.

  `:calendar_month` in `presets` (the Money pages' `Filters.money_presets/0`)
  draws a month field beside the buttons: a Koyomi month picker that opens
  on the current month, steps by year and is keyboard-operable. Choosing a
  month posts `month=YYYY-MM`, which `to_params/3` writes as that whole UTC
  calendar month in `from`/`to`; the field shows that month again, and
  `this_month` / `last_month` from older links, while it is in force.
  """
  @spec window_picker(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def window_picker(assigns) do
    {window, from, to} =
      case assigns.filter.time_range do
        nil -> {nil, nil, nil}
        %{window: window} when not is_nil(window) -> {window, nil, nil}
        %{from: from, to: to} -> {nil, from, to}
      end

    month? = :calendar_month in assigns.presets
    picked_month = if month?, do: Filters.picker_month(assigns.filter)

    assigns =
      assign(assigns,
        window: window,
        from: local(from),
        to: local(to),
        buttons:
          assigns.presets |> Filters.presets_with(assigns.filter) |> List.delete(:calendar_month),
        month?: month?,
        month: picked_month,
        this_month:
          DateTime.utc_now() |> DateTime.to_date() |> Date.to_iso8601() |> binary_part(0, 7),
        # A chosen month is shown by the month field, not as a custom range.
        range_open?: (from != nil or to != nil) and is_nil(picked_month)
      )

    ~H"""
    <div class="flex flex-wrap items-center gap-2">
      <span
        :if={@label}
        id={"#{@prefix}-window-label"}
        class="text-xs font-medium text-base-content/60"
      >
        {@label}
      </span>
      <div
        class="join flex-wrap"
        role="radiogroup"
        aria-labelledby={@label && "#{@prefix}-window-label"}
        aria-label={is_nil(@label) && "Window"}
      >
        <input
          :for={preset <- @buttons}
          id={"#{@prefix}-window-#{preset}"}
          type="radio"
          name="window"
          value={preset}
          checked={@window == preset}
          aria-label={Filters.preset_label(preset)}
          class="join-item btn btn-sm"
        />
      </div>
      <div :if={@month?} class="ix-window-month flex items-center gap-1">
        <span class="text-xs font-medium text-base-content/60">
          {Filters.preset_label(:calendar_month)}
        </span>
        <IxwayWeb.CoreComponents.calendar_input
          id={"#{@prefix}-month"}
          type="month"
          name="month"
          value={@month}
          max={@this_month}
          label="Month (UTC)"
          class="max-w-full"
        />
      </div>
      <details
        id={"#{@prefix}-custom-range"}
        class="ix-custom-range w-full min-w-0"
        open={@range_open?}
      >
        <summary class="w-fit cursor-pointer py-1 text-sm font-medium text-muted">
          Custom range
        </summary>
        <div class="ix-date-range flex max-w-full flex-wrap gap-2">
          <div
            :for={{name, label, value} <- [{"from", "From (UTC)", @from}, {"to", "To (UTC)", @to}]}
            class="min-w-0"
          >
            <span class="block text-xs text-muted">{label}</span>
            <IxwayWeb.CoreComponents.calendar_input
              id={"#{@prefix}-#{name}"}
              type="datetime-local"
              name={name}
              value={value}
              phx-debounce="300"
              label={label}
              class="max-w-full"
            />
          </div>
        </div>
      </details>
    </div>
    """
  end

  defp local(nil), do: nil
  defp local(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  attr :id, :string, default: "scope-banner"
  attr :filter, Filter, required: true

  attr :opts, :list,
    required: true,
    doc: "the page's filter opts, so a chip's ✕ encodes as the page does"

  attr :via, :atom, default: nil, doc: "the origin nav id, from `IxwayWeb.Filters.via/1`"

  attr :clear, :string,
    required: true,
    doc: "the page's bare path; every chip patches relative to it"

  attr :options, :map,
    default: %{},
    doc: "the bar's option lists, so an id-valued chip carries its label"

  @doc """
  The chips that say what the page is narrowed to, and by whom.
  """
  @spec scope_banner(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def scope_banner(assigns) do
    entity = Keyword.fetch!(assigns.opts, :entity)

    chips =
      assigns.filter
      |> Filter.clauses()
      |> Enum.flat_map(
        &chips(
          &1,
          entity,
          assigns.filter,
          assigns.clear,
          assigns.opts,
          assigns.via,
          assigns.options
        )
      )

    assigns =
      assigns
      |> assign(:chips, chips)
      |> assign(:range_chip, range_chip(assigns.filter, assigns.clear, assigns.opts, assigns.via))
      |> assign(:origin, Filters.nav_entry(assigns.via))

    ~H"""
    <div
      :if={@origin || @range_chip || @chips != [] || @filter.invalid != []}
      id={@id}
      class="flex flex-wrap items-center gap-2"
    >
      <.link
        :if={@origin}
        id="scope-via"
        navigate={
          Filters.link(@origin.path, %Filter{entity: @filter.entity, time_range: @filter.time_range})
        }
        data-return-to={@origin.path}
        class="btn btn-ghost btn-xs gap-1"
      >
        <.icon name="hero-arrow-left" class="size-3" /> {@origin.label}
      </.link>

      <span :if={@range_chip} id="filter-chip-window" class="ix-chip">
        <.icon name="hero-clock" class="size-3" />
        {@range_chip.label}
        <.link
          patch={@range_chip.without}
          id="filter-chip-window-remove"
          aria-label="Remove window"
          class="ix-chip-x ml-0.5 hover:text-error"
        >
          ✕
        </.link>
      </span>

      <span :for={chip <- @chips} id={chip.id} class="ix-chip">
        <.icon name="hero-funnel" class="size-3" />
        {chip.label}
        <.link
          patch={chip.without}
          id={chip.id <> "-remove"}
          aria-label={"Remove " <> chip.label}
          class="ix-chip-x ml-0.5 hover:text-error"
        >
          ✕
        </.link>
      </span>

      <%!--
        Never dropped silently (R5): a dimension this page cannot apply is
        visible as an ignored chip, so a drill that lands here shows the whole
        population under a chip that says so — not a silent slice.
      --%>
      <div :if={@filter.invalid != []} id="filter-invalid" class="flex flex-wrap items-center gap-1">
        <span
          :for={entry <- @filter.invalid}
          id={"filter-ignored-#{slug(entry.param)}"}
          class="badge badge-warning badge-sm gap-1"
          title={"ignored: #{reason(entry.reason)}"}
        >
          <.icon name="hero-exclamation-triangle" class="size-3" />
          ignored {entry.param}={shown(entry.raw)}
        </span>
      </div>
    </div>
    """
  end

  defp chips({field_name, op, values}, entity, filter, clear, opts, via, options)
       when op in [:in, :nin] do
    field = Model.field(entity, field_name)
    labels = Map.get(options, field_name, [])

    Enum.map(values, fn value ->
      %{
        id: chip_id(field_name, value),
        label: Filters.chip_label(field, op, value, labels),
        without:
          Filters.link(
            clear,
            Filter.without_value(filter, field_name, value),
            Keyword.put(opts, :via, via)
          )
      }
    end)
  end

  defp chips({field_name, op, value} = leaf, entity, filter, clear, opts, via, options) do
    field = Model.field(entity, field_name)

    [
      %{
        id: chip_id(field_name, value),
        label: Filters.chip_label(field, op, value, Map.get(options, field_name, [])),
        without: Filters.link(clear, Filter.drop(filter, leaf), Keyword.put(opts, :via, via))
      }
    ]
  end

  # A preset is the picker's business; an absolute range arrived by link (a
  # chart bar) and is worth a chip the reader can take off.
  defp range_chip(%Filter{time_range: %{window: nil} = range} = filter, clear, opts, via) do
    label = Filters.window_label(filter)

    %{
      label: capitalize_first(label),
      without: Filters.link(clear, %{filter | time_range: nil}, Keyword.put(opts, :via, via)),
      range: range
    }
  end

  defp range_chip(_filter, _clear, _opts, _via), do: nil

  # `String.capitalize/1` lowers the rest, which turned "UTC" into "utc" and
  # "Nov" into "nov"; only the first letter is raised.
  defp capitalize_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp capitalize_first(text), do: text

  # The field name is slugged too, not just the value: a joined field is
  # `session.archetype`, and a dot in an id makes `#filter-chip-session.…`
  # read as an id plus a class. A no-op for every undotted name.
  defp chip_id(field_name, value),
    do: "filter-chip-#{slug(Filters.url_name(field_name))}-#{slug(value)}"

  # `dom_id/1` over this module's own stringification: a chip's value may be a
  # Decimal, a DateTime or a range, and `to_string/1` renders none of the
  # three the way the URL carries them. An absent bound slugs to nothing
  # rather than to "none", so an open-ended range keeps its id stable.
  defp slug({min, max}), do: slug("#{str(min)}-#{str(max)}")
  defp slug(value), do: value |> str() |> dom_id()

  defp str(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  defp str(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp str(nil), do: ""
  defp str(value), do: to_string(value)

  defp shown(value) when is_binary(value), do: value
  defp shown(value) when is_list(value), do: Enum.map_join(value, ",", &shown/1)
  defp shown(value), do: inspect(value)

  defp reason(:unknown_dimension), do: "no such dimension"
  defp reason(:not_on_this_page), do: "this page cannot filter by it"
  defp reason(:invalid_value), do: "the value did not parse"
  defp reason(:unknown_window), do: "no such window preset"
  defp reason(:op_not_allowed), do: "that operator does not apply here"
  defp reason(:individual_level_off), do: "person pages are off (insights.individual_level)"

  defp reason(:below_floor),
    do: "a person is under the aggregation floor (insights.min_group_size)"

  defp reason(other), do: to_string(other)
end
