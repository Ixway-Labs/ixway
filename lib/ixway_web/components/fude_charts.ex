defmodule IxwayWeb.FudeCharts do
  @moduledoc """
  Fude's conventional plots over already authorized rows. No chart executes
  a query. Exact server-formatted figures remain in a semantic table; only
  plot geometry uses Fude's numerical representation. Charts with per-mark
  links retain the native renderer until equivalent link semantics exist.

  `IxwayWeb.Charts.bar/1` sends only counts, tokens, ratios and unitless
  values here: Fude writes its axis and tooltip numbers in the browser, so
  money and durations, whose forms `IxwayWeb.Charts.format/2` owns, and
  estimated bars, which Fude cannot dash, draw natively.
  """
  use Phoenix.Component

  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :unit, :atom, default: nil
  attr :label, :string, default: nil

  @spec bar(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def bar(assigns) do
    assigns =
      assign(assigns, :spec, bar_spec(assigns.rows, assigns.unit, assigns.label))

    ~H"""
    <div id={@id <> "-presentation"} class="ix-fude-presentation">
      <Fude.Components.chart id={@id} chart={@spec} table={false} animate={false} />
      <div class="ix-fude-figures sr-only">
        <%!-- sort: none — figures follow chart order and provide its accessible equivalent. --%>
        <%!-- drill: none — accessible figures repeat the chart; linked charts use the native renderer. --%>
        <table aria-label={@label || "Chart figures"}>
          <thead>
            <tr>
              <th>Time or label</th><th>Series</th><th>Value</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @rows}>
              <td>{row.x}</td><td>{row.series}</td><td>{IxwayWeb.Charts.format(row.value, @unit)}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  defp bar_spec(rows, unit, label),
    do:
      Fude.bar(rows,
        x: [field: :x, title: ""],
        y: channel(unit),
        description: label,
        height: 220,
        horizontal: true
      )

  defp channel(:usd), do: [field: :value, title: "Cost", format: {:currency, "USD"}, digits: 2]
  defp channel(:ratio), do: [field: :value, title: "Share", format: :percent, digits: 1]

  defp channel(unit) when unit in [:tokens, :count],
    do: [field: :value, title: "Count", format: :integer]

  defp channel(:ms), do: [field: :value, title: "Milliseconds", format: :number, digits: 0]
  defp channel(:minutes), do: [field: :value, title: "Minutes", format: :number, digits: 2]
  defp channel(_), do: [field: :value, format: :number]
end
