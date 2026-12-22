defmodule IxwayWeb.AskChart do
  @moduledoc """
  A chart Ask's model asked for with `render_chart` (ADR-0138), drawn
  through `IxwayWeb.Charts` — the one renderer every query result uses —
  from the rows of the result it names.

  The model's part is the binding: which held result, which type, which
  columns. Every number comes from the `Ixway.Query.Presenter.Result` the
  loop kept under that `result_id`, so a chart cannot show a figure no
  query returned. `Ixway.Ask.Tools` has already checked the columns exist
  and suit the type; this only adapts rows to the shapes `Charts` takes —
  a line's series through `Ixway.Query.Presenter.series/4`, the same
  top-five-plus-other rule a timeseries result follows.
  """

  use Phoenix.Component

  alias Ixway.Query.Presenter
  alias Ixway.Query.Presenter.Result
  alias IxwayWeb.{AskAnswer, Charts, QueryColumns}

  attr :id, :string, required: true
  attr :chart, :map, required: true, doc: "the binding `render_chart` validated"
  attr :result, Result, required: true, doc: "the held result it names"

  attr :targets, :map,
    default: %{},
    doc:
      "the panel's `AskAnswer.targets/3`: where each id may link for this asker; none links without it"

  @doc "The chart, by type."
  @spec chart(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def chart(%{chart: %{type: "bar"}} = assigns) do
    assigns =
      assign(assigns,
        rows:
          Enum.map(
            assigns.result.rows,
            &%{
              label:
                QueryColumns.value_label(
                  column(assigns.result, assigns.chart.x),
                  &1[assigns.chart.x]
                ),
              value: &1[assigns.chart.y]
            }
          ),
        label: accessible_name(assigns.chart, assigns.result)
      )

    ~H"""
    <Charts.bar id={@id} rows={@rows} unit={unit(@chart)} label={@label} />
    """
  end

  def chart(%{chart: %{type: "line"} = chart} = assigns) do
    assigns =
      assign(assigns,
        series: Presenter.series(assigns.result.rows, chart.x, chart.series, chart.y),
        label: accessible_name(chart, assigns.result)
      )

    ~H"""
    <Charts.line id={@id} series={@series} unit={unit(@chart)} label={@label} />
    """
  end

  def chart(%{chart: %{type: "table"} = chart} = assigns) do
    names = Enum.reject([chart.x, chart.y, chart.series], &is_nil/1)

    display = QueryColumns.display(assigns.result)

    columns =
      Enum.flat_map(names, fn name ->
        Enum.filter(display, &(&1.name == name))
      end)

    assigns = assign(assigns, columns: columns)

    ~H"""
    <Charts.table id={@id} columns={@columns} rows={@result.rows} />
    """
  end

  def chart(%{chart: %{type: "comparison"} = chart} = assigns) do
    assigns =
      assign(assigns,
        rows:
          Enum.map(
            assigns.result.rows,
            &%{
              label:
                "#{QueryColumns.value_label(column(assigns.result, chart.x), &1[chart.x])} · " <>
                  QueryColumns.value_label(column(assigns.result, chart.series), &1[chart.series]),
              value: &1[chart.y]
            }
          ),
        label:
          "Comparison of #{name(assigns.result, chart.y)} by #{name(assigns.result, chart.x)} and #{name(assigns.result, chart.series)}"
      )

    ~H"""
    <Charts.bar id={@id} rows={@rows} unit={unit(@chart)} label={@label} />
    """
  end

  def chart(%{chart: %{type: type} = chart} = assigns) when type in ["cards", "timeline"] do
    rows =
      if type == "timeline",
        do: Enum.sort_by(assigns.result.rows, &{is_nil(&1[chart.x]), &1[chart.x] || ""}),
        else: assigns.result.rows

    assigns =
      assign(assigns,
        rows: Enum.take(rows, 12),
        targets: Map.take(assigns.targets, Enum.flat_map(rows, &Map.values/1)),
        x: column(assigns.result, chart.x),
        y: column(assigns.result, chart.y) || %{type: nil, unit: unit(chart)},
        series: chart.series && column(assigns.result, chart.series)
      )

    ~H"""
    <div id={@id} class="min-w-0">
      <ol aria-label={"#{@chart.type} from query result"} class="flex min-w-0 flex-col gap-2">
        <li
          :for={{row, index} <- Enum.with_index(@rows)}
          class="min-w-0 rounded-box border border-base-300 p-3"
        >
          <p class="break-words text-xs text-base-content/60">{value(row[@chart.x], @x)}</p>
          <p class="mt-1 break-words text-sm font-medium tabular-nums">
            {value(row[@chart.y], @y)}
          </p>
          <p :if={@chart.series} class="mt-1 break-words text-xs">
            {value(row[@chart.series], @series)}
          </p>
          <AskAnswer.answer
            :if={row["id"]}
            id={"#{@id}-identity-#{index}"}
            text={row["id"]}
            targets={@targets}
          />
        </li>
      </ol>
      <p :if={length(@result.rows) > 12} class="mt-2 text-xs text-base-content/60">
        Showing 12 of {length(@result.rows)} returned records.
      </p>
    </div>
    """
  end

  # The chart's unit as the chart components take it: a chart whose answer
  # names no unit is unitless (`:none`), never nil.
  defp unit(%{unit: nil}), do: :none
  defp unit(%{unit: unit}), do: unit

  # A result column by name, with its reader-facing label and unit
  # (`IxwayWeb.QueryColumns`); nil for a name the result does not have.
  defp column(_result, nil), do: nil

  defp column(result, name),
    do: result |> QueryColumns.display() |> Enum.find(&(&1.name == name))

  defp name(result, column_name) do
    case column(result, column_name) do
      %{label: label} -> label
      nil -> column_name
    end
  end

  # A card's value as its column reads (`Charts.cell/2`): money, tokens and
  # counts through the shared formatters, a timestamp in the reader's zone,
  # an enum value by its label. A value the result has no column for is text.
  defp value(nil, _column), do: "—"
  defp value(value, nil), do: to_string(value)
  defp value(value, column), do: Charts.cell(value, column)

  # What the chart shows, in the page's words rather than the model's: the
  # title is the model's and is shown as such; the accessible name says
  # what was actually plotted.
  defp accessible_name(%{y: y, x: x, series: nil}, result),
    do: "#{name(result, y)} by #{name(result, x)}"

  defp accessible_name(%{y: y, x: x, series: series}, result),
    do: "#{name(result, y)} by #{name(result, x)}, one line per #{name(result, series)}"
end
