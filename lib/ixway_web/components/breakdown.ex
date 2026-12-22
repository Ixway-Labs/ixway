defmodule IxwayWeb.Breakdown do
  @moduledoc """
  The breakdown panel: one measure by one dimension, drawn the same way on
  every page ("How each measure is shown" in `docs/design-system.md`).

      <Breakdown.breakdown
        id="spend-people"
        title="Spend by person"
        subtitle={Filters.window_short(@filter)}
        rows={@people_rows}
        unit={:usd}
        total={@summary.cost_usd}
        colors={@person_colors}
        heading="Person"
        measure={Terms.measure(:spend)}
        columns={[%{label: "Requests", field: :requests, unit: :count}]}
      />

  It composes `IxwayWeb.DashboardComponents.panel/1`, `IxwayWeb.Viz.viz/1`,
  `IxwayWeb.Charts.donut/1`, `IxwayWeb.Charts.bar/1` and the shared
  `IxwayWeb.DataTable`; it draws nothing itself. What it owns is the choice
  and the order:

    * up to six additive parts are a donut with the total in its centre;
      more are sorted bars in one colour. A unit that cannot be summed
      (`:ratio`, `:ms`, `:minutes`, or none) is never a donut.
    * rows rank by value; what the rows leave of `total`, and any rows past
      `max_bars`, are one "other" pinned after them; rows with no value come
      last. A row flagged `unpriced` goes last in the cost chart whatever
      partial amount it carries.
    * the table sits behind the Chart | Table switch, and rows that carry
      `tokens` add the Cost | Tokens switch. Both measures use one encoding.
    * no rows is the shared `empty_state`, or the page's `:empty` slot.

  Every id derives from `id`: the panel is `<id>-panel` (or `panel_id`),
  the toggle `<id>-viz` with its buttons `<id>-viz-show-chart`,
  `<id>-viz-show-table`, `<id>-viz-measure-cost` and
  `<id>-viz-measure-tokens`; the chart `<id>-donut` or `<id>-bar`, and
  `<id>-donut-tokens` or `<id>-bar-tokens`; the default table `<id>-rows`
  with its pinned remainder `<id>-other`; the empty state `<id>-empty`.

  The panel takes named inputs and ranks inside itself, so an unrelated
  assign change on the page skips it. Never pass it the whole assigns map.

  ## Colour

  Colour is per view, not global. A view that draws the same entities in
  several coloured panels (donuts, stacked trends, lines) calls `colors/2`
  once, where its rows are read, and passes the mapping as `colors` to each
  of them, so a model wears one colour across that view. The mapping names
  the view's largest entities; everything else is the neutral "other" hue.
  Across views the same model may wear another colour, so the label is
  always shown. Ranking bars are one colour whatever the mapping.
  """

  use Phoenix.Component

  import IxwayWeb.DashboardComponents, only: [panel: 1, empty_state: 1]
  import IxwayWeb.DashboardMetrics, only: [money: 1, token_count: 1, delimit: 1]

  import IxwayWeb.Viz, only: [viz: 1]

  alias IxwayWeb.Charts

  @additive [:usd, :tokens, :count]
  @donut_parts 6

  @typedoc """
  One part. `key` identifies the row in a colour mapping (the label when
  absent); `tokens` is the same row measured in tokens; `drill` is a href.
  `unpriced_count` is the requests the priced `value` leaves out: the table
  prints `$412.07 +3`, or `UNPRICED` when `value` is nil, and the badge
  links to `unpriced_href`. `unpriced: true` says nothing of the row is
  priced. `estimated: true` draws the part as an estimate. Fields that
  `columns` name ride along in the same map.
  """
  @type row :: %{
          required(:label) => String.t() | nil,
          required(:value) => term(),
          optional(:key) => term(),
          optional(:tokens) => integer() | nil,
          optional(:unpriced) => boolean(),
          optional(:unpriced_count) => non_neg_integer() | nil,
          optional(:unpriced_href) => String.t() | nil,
          optional(:estimated) => boolean(),
          optional(:drill) => String.t() | nil,
          optional(atom()) => term()
        }

  @typedoc """
  An extra table column: `label`, the row's `field`, and a `unit` that picks
  the cell's form (`:usd`, `:unit_usd`, `:tokens`, `:count`, `:ms`,
  `:ratio`; anything else prints as text). A nil value prints `—`.
  """
  @type column :: %{
          required(:label) => String.t(),
          required(:field) => atom(),
          optional(:unit) => atom() | nil
        }

  attr :id, :string, required: true, doc: "prefix of every id the panel draws"
  attr :panel_id, :string, default: nil, doc: "the panel's own id; `<id>-panel` by default"
  attr :title, :string, required: true, doc: "the panel heading, a noun: \"Spend by model\""
  attr :subtitle, :any, default: nil, doc: "the scope line, at most six words"
  attr :label, :string, default: nil, doc: "the chart's accessible name; defaults to the title"
  attr :token_label, :string, default: nil, doc: "the token chart's accessible name"
  attr :rows, :list, required: true, doc: "[row]; see `t:row/0`"
  attr :unit, :atom, required: true, doc: "the value's unit: `:usd`, `:tokens`, `:count`, …"

  attr :total, :any,
    default: nil,
    doc: "the whole the rows are parts of; what they leave is \"other\". Defaults to their sum"

  attr :token_total, :any, default: nil, doc: "the same whole in tokens"
  attr :caption, :string, default: nil, doc: "the small caption under the donut's centre total"
  attr :token_caption, :string, default: "tokens"

  attr :colors, :map,
    default: nil,
    doc: "the view's `%{row key => hue}` from `colors/2`; without it hues follow rank"

  attr :estimated, :boolean,
    default: false,
    doc: "every part is an estimate, not a recorded figure"

  attr :max_bars, :integer, default: 12, doc: "bars drawn before the rest fold into \"other\""
  attr :heading, :string, default: "Name", doc: "the default table's first column"
  attr :measure, :string, default: "Value", doc: "the default table's value column"
  attr :token_measure, :string, default: "Tokens", doc: "the default table's token column"

  attr :columns, :list,
    default: [],
    doc: "[column] the default table adds after its measures; see `t:column/0`"

  attr :empty_reason, :atom,
    default: :window,
    doc: "the `empty_state` reason with no rows: `:window`, `:filtered`, `:none_yet`, …"

  attr :empty_title, :string, default: "Nothing in this window", doc: "at most eight words"

  attr :default, :string,
    values: ~w(chart table),
    default: "chart",
    doc: "the view the panel opens on; `table` when its rows are the page's own list"

  attr :class, :any, default: nil, doc: "classes on the panel"

  slot :info, doc: "a definition or caveat, drawn as an (i) in the header" do
    attr :label, :string
  end

  slot :actions, doc: "header links such as Explore and Export"
  slot :controls, doc: "a control above the chart, such as a dimension choice"
  slot :empty, doc: "replaces the default `empty_state` when there are no rows"
  slot :table, doc: "the page's own table; replaces the default one"
  slot :footer, doc: "a note under the chart and table, outside the switch"

  @doc "The breakdown panel. See the module documentation."
  @spec breakdown(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def breakdown(assigns) do
    rows = Enum.map(assigns.rows, &mark_estimated(&1, assigns.estimated))
    tokens? = Enum.any?(rows, &Map.has_key?(&1, :tokens))

    cost = parts(rows, :value, assigns.unit, assigns.total)
    tokens = if tokens?, do: parts(rows, :tokens, :tokens, assigns.token_total)

    mode =
      mode(length(rows) + remainders([cost, tokens]), measured_units(assigns.unit, tokens?))

    assigns =
      assign(assigns,
        rows: rows,
        label: assigns.label || assigns.title,
        tokens?: tokens?,
        mode: mode,
        other: cost.remainder,
        cost_rows: drawn(cost, mode, assigns.max_bars, additive?(assigns.unit)),
        token_rows: tokens && drawn(tokens, mode, assigns.max_bars, true)
      )

    ~H"""
    <.panel
      id={@panel_id || "#{@id}-panel"}
      class={@class}
      viz={if @rows != [], do: "#{@id}-viz"}
      viz_default={@default}
      title={@title}
      subtitle={@subtitle}
    >
      <:info :for={info <- @info} label={info[:label]}>{render_slot(info)}</:info>
      <:actions :if={@actions != []}>{render_slot(@actions)}</:actions>
      {render_slot(@controls)}
      <div :if={@rows == [] and @empty != []}>{render_slot(@empty)}</div>
      <.empty_state
        :if={@rows == [] and @empty == []}
        id={"#{@id}-empty"}
        reason={@empty_reason}
        title={@empty_title}
      />
      <.viz :if={@rows != []} panel_toggle id={"#{@id}-viz"} title={@label} default={@default}>
        <:chart>
          <.chart
            id={@id}
            mode={@mode}
            rows={@cost_rows}
            unit={@unit}
            caption={@caption}
            label={@label}
            colors={@colors}
          />
        </:chart>
        <:tokens :if={@tokens?}>
          <.chart
            id={@id}
            suffix="-tokens"
            mode={@mode}
            rows={@token_rows}
            unit={:tokens}
            caption={@token_caption}
            label={@token_label || "#{@label} (tokens)"}
            colors={@colors}
          />
        </:tokens>
        <:table>
          <%= if @table != [] do %>
            {render_slot(@table)}
          <% else %>
            <.rows_table
              id={@id}
              label={@label}
              rows={ranked(@rows)}
              other={@other}
              unit={@unit}
              heading={@heading}
              measure={@measure}
              token_measure={@token_measure}
              tokens?={@tokens?}
              columns={@columns}
            />
          <% end %>
        </:table>
      </.viz>
      {render_slot(@footer)}
    </.panel>
    """
  end

  @doc """
  The drawing for `parts` parts of a value in `unit` (or of several units,
  when one panel switches between measures): `:donut` for up to six parts
  that add up, otherwise `:bars`.
  """
  @spec mode(parts :: non_neg_integer(), unit :: atom() | [atom()]) :: :donut | :bars
  def mode(parts, units) when is_list(units) do
    if parts <= @donut_parts and Enum.all?(units, &additive?/1), do: :donut, else: :bars
  end

  def mode(parts, unit), do: mode(parts, [unit])

  @doc """
  One colour per entity for a whole view, built once where the view reads
  its rows and passed as `colors` to every coloured panel on it
  (`breakdown/1`, `Charts.donut/1`, `Charts.stacked/1`, `Charts.line/1`).

  `entities` is either keys already ranked largest first, or `{key, value}`
  pairs that this ranks by value (largest first, unknown last, ties by key).
  The first `limit` keys (at most the palette's five hues) take the hues in
  order; any key the mapping does not name draws in the neutral "other"
  hue. It never hands out lime or a route tint.

      colors = Breakdown.colors(Enum.map(models, &{&1.model, &1.cost_usd}))
      #=> %{"claude-sonnet" => "session", "gpt-4o" => "agent", …}

  Colour is per view: the label is always shown, because the same entity
  may wear another colour on another view.
  """
  @spec colors(entities :: [term()] | [{term(), term()}], opts :: [limit: pos_integer()]) ::
          %{optional(term()) => String.t()}
  def colors(entities, opts \\ []) do
    palette = Charts.palette()
    limit = opts |> Keyword.get(:limit, length(palette)) |> min(length(palette))

    entities
    |> rank_entities()
    |> Enum.uniq()
    |> Enum.take(limit)
    |> Enum.zip(palette)
    |> Map.new()
  end

  @doc """
  The hue `colors` gives `key`: its own when the mapping names it, otherwise
  `Charts.other_hue/0`. For a hand-drawn swatch beside a mapped chart.
  """
  @spec hue(colors :: map() | nil, key :: term()) :: String.t()
  def hue(colors, key) when is_map(colors), do: Map.get(colors, key, Charts.other_hue())
  def hue(nil, _key), do: Charts.other_hue()

  # `{key, value}` pairs rank by value; bare keys keep the caller's order.
  defp rank_entities([{_key, _value} | _] = pairs) do
    pairs
    |> Enum.sort(fn {ka, va}, {kb, vb} -> rank_before?({va, ka}, {vb, kb}) end)
    |> Enum.map(&elem(&1, 0))
  end

  defp rank_entities(keys), do: keys

  defp rank_before?({nil, ka}, {nil, kb}), do: ka <= kb
  defp rank_before?({nil, _ka}, _b), do: false
  defp rank_before?(_a, {nil, _kb}), do: true

  defp rank_before?({va, ka}, {vb, kb}) do
    {na, nb} = {Charts.number(va), Charts.number(vb)}
    if na == nb, do: ka <= kb, else: na > nb
  end

  attr :id, :string, required: true
  attr :suffix, :string, default: ""
  attr :mode, :atom, required: true
  attr :rows, :list, required: true
  attr :unit, :atom, required: true
  attr :caption, :string, default: nil
  attr :label, :string, required: true
  attr :colors, :map, default: nil

  defp chart(%{mode: :donut} = assigns) do
    ~H"""
    <Charts.donut
      id={"#{@id}-donut#{@suffix}"}
      rows={@rows}
      unit={@unit}
      max_parts={6}
      ordered
      center
      caption={@caption}
      label={@label}
      colors={@colors}
    />
    """
  end

  # Bars are one colour: a ranking's identity is its label.
  defp chart(assigns) do
    ~H"""
    <Charts.bar id={"#{@id}-bar#{@suffix}"} rows={@rows} unit={@unit} ordered label={@label} />
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :rows, :list, required: true
  attr :other, :any, required: true
  attr :unit, :atom, required: true
  attr :heading, :string, required: true
  attr :measure, :string, required: true
  attr :token_measure, :string, required: true
  attr :tokens?, :boolean, required: true
  attr :columns, :list, required: true

  # The exact figures when the page brings no table of its own: the rows in
  # the chart's order, sortable, with the remainder pinned under them.
  defp rows_table(assigns) do
    assigns =
      assign(assigns,
        items: assigns.rows |> Enum.with_index() |> Enum.map(fn {row, i} -> %{row: row, i: i} end)
      )

    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id={"#{@id}-rows"}
      rows={@items}
      row_id={& &1.i}
      row_drill={&Map.get(&1.row, :drill)}
      label={@label}
    >
      <:col :let={item} label={@heading} sort={&(&1.row.label || "")} field={:label}>
        {item.row.label || "—"}
      </:col>
      <:col
        :let={item}
        label={@measure}
        sort={&sortable(&1.row.value)}
        field={:value}
        align="right"
        class="is-num"
      >
        <.cell row={item.row} value={item.row.value} unit={@unit} />
      </:col>
      <:col
        :let={item}
        :if={@tokens?}
        label={@token_measure}
        sort={&sortable(Map.get(&1.row, :tokens))}
        field={:tokens}
        align="right"
        class="is-num"
      >
        <.token_count count={Map.get(item.row, :tokens)} />
      </:col>
      <:col
        :let={item}
        :for={column <- @columns}
        label={column.label}
        sort={&sortable(Map.get(&1.row, column.field))}
        field={column.field}
        align={if numeric?(column[:unit]), do: "right"}
        class={numeric?(column[:unit]) && "is-num"}
      >
        <.cell row={%{}} value={Map.get(item.row, column.field)} unit={column[:unit]} />
      </:col>
    </.live_component>
    <p
      :if={@other}
      id={"#{@id}-other"}
      class="flex items-center gap-4 border-t border-base-300 px-3 py-2 text-sm text-base-content/70"
    >
      <span>other</span>
      <span class="ml-auto tabular-nums"><.cell row={%{}} value={@other} unit={@unit} /></span>
    </p>
    """
  end

  attr :row, :map, required: true
  attr :value, :any, required: true
  attr :unit, :atom, required: true

  # One figure in the unit's form: money through `<.money>` with its
  # unpriced and estimate states, tokens and counts grouped in full.
  defp cell(%{unit: :usd} = assigns) do
    ~H"""
    <.money
      amount={@value}
      unpriced={@value == nil and Map.get(@row, :unpriced, false) == true}
      unpriced_count={Map.get(@row, :unpriced_count)}
      unpriced_href={Map.get(@row, :unpriced_href)}
      estimated={Map.get(@row, :estimated, false) == true}
    />
    """
  end

  defp cell(%{unit: :unit_usd} = assigns) do
    ~H"""
    <.money amount={@value} unit estimated={Map.get(@row, :estimated, false) == true} />
    """
  end

  defp cell(%{unit: :tokens} = assigns), do: ~H"<.token_count count={@value} />"
  defp cell(%{unit: :count} = assigns), do: ~H"{delimit(@value)}"
  defp cell(assigns), do: ~H"{Charts.format(@value, @unit)}"

  defp numeric?(unit), do: unit in [:usd, :unit_usd, :tokens, :count, :ms, :minutes, :ratio]

  defp sortable(nil), do: nil
  defp sortable(value) when is_binary(value), do: Charts.number(value)
  defp sortable(%Decimal{} = value), do: Decimal.to_float(value)
  defp sortable(value), do: value

  defp mark_estimated(row, true), do: Map.put(row, :estimated, true)
  defp mark_estimated(row, false), do: row

  # The chart's order for the table: ranked by value, the rows with nothing
  # to rank by (or flagged unpriced) after them.
  defp ranked(rows) do
    {last, known} = Enum.split_with(rows, &last?/1)
    Enum.sort_by(known, &Charts.number(&1.value), :desc) ++ last
  end

  # A row with no value, or wholly unpriced, has nothing to rank by.
  defp last?(row), do: Map.get(row, :value) == nil or Map.get(row, :unpriced, false) == true

  defp additive?(unit), do: unit in @additive

  defp measured_units(unit, true), do: [unit, :tokens]
  defp measured_units(unit, false), do: [unit]

  defp remainders(measures),
    do: if(Enum.any?(measures, &(&1 && &1.remainder)), do: 1, else: 0)

  # One measure of the rows: ranked leaders, what the total leaves, and the
  # rows with nothing to rank by. Only a unit that adds up has a remainder.
  defp parts(rows, field, unit, total) do
    {unknown, known} =
      rows
      |> Enum.map(&part(&1, field))
      |> Enum.split_with(&(&1.value == nil or &1.last?))

    known = Enum.sort_by(known, &Charts.number(&1.value), :desc)

    %{
      known: known,
      unknown: unknown,
      remainder: additive?(unit) && remainder(total, known ++ unknown)
    }
  end

  defp part(row, field) do
    %{
      label: row.label,
      key: key(row),
      value: Map.get(row, field),
      drill: Map.get(row, :drill),
      estimated: Map.get(row, :estimated, false) == true,
      # Unpriced is a statement about cost; the same row may rank by tokens.
      last?: field == :value and Map.get(row, :unpriced, false) == true
    }
  end

  defp key(row), do: Map.get(row, :key, row.label)

  # What the stated total holds beyond the rows; nil when the rows are all of it.
  defp remainder(nil, _parts), do: nil

  defp remainder(total, parts) do
    left = Charts.number(total) - sum(parts)
    if left > 0 and left > Charts.number(total) * 1.0e-6, do: tidy(left)
  end

  defp sum(parts), do: parts |> Enum.map(&Charts.number(&1.value)) |> Enum.sum()

  defp tidy(number) when is_integer(number), do: number
  defp tidy(number), do: Float.round(number, 6)

  defp drawn(measure, :donut, _max_bars, _additive?),
    do: strip(measure.known ++ other(measure.remainder) ++ measure.unknown)

  # Bars past `max_bars` join the remainder when the unit adds up; a ranking
  # that cannot be summed just ends, and the table has the rest.
  defp drawn(measure, :bars, max_bars, additive?) do
    # "other" takes a bar's place only where there is an "other" to draw.
    fold? = additive? and length(measure.known) > max_bars
    {leaders, rest} = Enum.split(measure.known, if(fold?, do: max_bars - 1, else: max_bars))

    folded =
      if additive? and (rest != [] or measure.remainder),
        do: tidy(sum(rest) + (measure.remainder || 0))

    strip(leaders ++ other(folded) ++ measure.unknown)
  end

  defp other(value) when value in [nil, false], do: []

  defp other(value),
    do: [
      %{
        label: "other",
        key: "other",
        value: value,
        drill: nil,
        hue: Charts.other_hue(),
        estimated: false,
        last?: false
      }
    ]

  defp strip(parts), do: Enum.map(parts, &Map.delete(&1, :last?))
end
