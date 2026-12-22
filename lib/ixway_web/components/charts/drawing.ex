defmodule IxwayWeb.Charts.Drawing do
  @moduledoc "Shared SVG marks, accessible readouts, series colors and unit formatting."

  use Phoenix.Component

  alias IxwayWeb.{DurationText, Metric}

  @palette ~w(session agent turn message block)
  @other "overhead"

  @width 720
  @height 220
  @pad_left 56
  @pad_right 16
  @pad_top 12
  @pad_bottom 28

  @doc "Default SVG canvas size and plot margins in user units."
  @spec dimensions() :: %{atom() => pos_integer()}
  def dimensions,
    do: %{
      width: @width,
      height: @height,
      pad_left: @pad_left,
      pad_right: @pad_right,
      pad_top: @pad_top,
      pad_bottom: @pad_bottom
    }

  # An estimate: a dashed outline over a faint tint of the hue, never the
  # solid fill of a recorded figure. The stroke keeps its width and dashes
  # however the viewBox stretches.
  @doc "Marks an estimate with a dashed stroke and a faint fill in the series hue."
  @spec estimated_style(hue :: String.t()) :: String.t()
  def estimated_style(hue),
    do:
      "fill: var(--flame-#{hue}-fill); fill-opacity: 0.3; stroke: var(--flame-#{hue}-line); " <>
        "stroke-width: 1.5; stroke-dasharray: 4 3; vector-effect: non-scaling-stroke"

  attr :href, :string, default: nil
  attr :label, :string, default: nil
  slot :inner_block, required: true

  # R11: a mark with a drill is an `<a>`, focusable and named; without one it
  # remains keyboard-readable without pretending to navigate. Works inside an `<svg>` and around HTML alike.
  @doc "Makes a chart mark keyboard-readable, linking only when the datum has a drill."
  @spec mark(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def mark(%{href: nil} = assigns) do
    ~H"""
    <a
      class="ix-chart-mark"
      tabindex="0"
      role="group"
      aria-label={@label}
      data-flame-frame
      data-tip-headline={@label}
    >
      {render_slot(@inner_block)}
    </a>
    """
  end

  def mark(assigns) do
    ~H"""
    <.link
      navigate={@href}
      class="ix-mark-link ix-chart-mark"
      aria-label={@label}
      data-flame-frame
      data-tip-headline={@label}
    >
      {render_slot(@inner_block)}
    </.link>
    """
  end

  @doc "Provides the manual popover shared by mouse and keyboard chart inspection."
  @spec readout(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def readout(assigns) do
    ~H"""
    <div class="ix-tip" popover="manual" data-flame-tip aria-hidden="true"></div>
    """
  end

  @doc """
  A value as its unit reads: money as `IxwayWeb.Metric.money/1` (`$1,234.50`,
  `<$0.01`, `−$12.30`), tokens and counts as `IxwayWeb.Metric.delimit/1`
  (grouped whole numbers from an integer, float or `Decimal`), a ratio as
  `IxwayWeb.DashboardMetrics.percent/1` (`63.4%`), a latency as
  `IxwayWeb.DurationText`, a size as `IxwayWeb.Metric.bytes/1`. `nil` is an
  em dash.
  """
  @spec format(value :: term(), unit :: atom() | nil) :: String.t()
  def format(nil, _unit), do: "—"

  def format(value, :usd) when is_number(value) or is_binary(value) or is_struct(value, Decimal),
    do: Metric.money(value)

  # The cost of one request or turn, or a per-request average: four decimals.
  def format(value, :unit_usd)
      when is_number(value) or is_binary(value) or is_struct(value, Decimal),
      do: Metric.money(value, unit: true)

  def format(value, unit)
      when unit in [:tokens, :count] and (is_number(value) or is_struct(value, Decimal)),
      do: Metric.delimit(value)

  def format(value, :ratio) when is_number(value) or is_struct(value, Decimal),
    do: IxwayWeb.DashboardMetrics.percent(value)

  def format(value, :bytes) when is_number(value) or is_struct(value, Decimal),
    do: Metric.bytes(value)

  def format(value, :ms) when is_number(value), do: DurationText.format(value)
  def format(value, :minutes) when is_number(value), do: DurationText.format(value * 60_000)
  def format(value, _unit) when is_float(value), do: to_string(Float.round(value, 2))
  def format(value, _unit) when is_binary(value), do: value
  def format(value, _unit), do: to_string(value)

  @doc """
  The categorical hues a chart assigns by position, in order. A view that
  wants one colour per entity across several panels assigns from this list
  once and passes each row's `hue`.
  """
  @spec palette() :: [String.t()]
  def palette, do: @palette

  @doc "The hue reserved for a remainder (\"other\")."
  @spec other_hue() :: String.t()
  def other_hue, do: @other

  defp hue("other", _i), do: @other
  defp hue(_key, i), do: Enum.at(@palette, rem(i, length(@palette)))

  # A view's mapping, when it gives one, decides every hue: a key it names
  # keeps its colour wherever it ranks, and any other key is the "other" hue.
  # Only a palette hue passes, so a mapping cannot paint lime or a route tint.
  @doc "Uses the caller’s color assignment when supplied and otherwise ranks the series."
  @spec view_hue(colors :: map() | nil, key :: term(), rank :: non_neg_integer()) :: String.t()
  def view_hue(nil, key, i), do: hue(key, i)
  def view_hue(colors, key, _i) when is_map(colors), do: colors |> Map.get(key) |> palette_hue()

  defp palette_hue(hue) when hue in @palette, do: hue
  defp palette_hue(_hue), do: @other

  @doc "Converts a chart value to a number for plotting, returning zero for a missing or nonnumeric string."
  @spec number(value :: term()) :: number()
  def number(nil), do: 0
  def number(%Decimal{} = d), do: Decimal.to_float(d)
  def number(n) when is_number(n), do: n

  def number(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> 0
    end
  end

  # The y-axis labels are right-aligned against the plot's left edge, and the
  # SVG clips at x = 0: a fixed 56-unit gutter cut "1,063,932" to "063,932".
  # The gutter grows with the widest label instead, at the axis font's advance
  # (12px JetBrains Mono, 0.6em; rounded up so a digit never touches the edge)
  # plus the 6-unit gap to the axis and a little air before the edge.
  @axis_char_width 7.5
  @axis_gap 10

  @doc "Computes a left margin wide enough for the given axis label."
  @spec gutter(label :: String.t()) :: pos_integer()
  def gutter(label) do
    max(@pad_left, ceil(String.length(label) * @axis_char_width) + @axis_gap)
  end

  @doc "Formats an SVG coordinate to at most one fractional digit."
  @spec fmt(value :: number() | String.t()) :: String.t()
  def fmt(n) when is_float(n), do: :erlang.float_to_binary(n, decimals: 1)
  def fmt(n), do: to_string(n)
end
