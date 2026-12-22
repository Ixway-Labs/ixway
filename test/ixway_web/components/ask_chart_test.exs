defmodule IxwayWeb.AskChartTest do
  @moduledoc """
  A chart Ask's model asked for (ADR-0138) is drawn through
  `IxwayWeb.Charts` from the rows of the result it names — the binding is
  the model's, every number is the query's.
  """

  use IxwayWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Ixway.Query.Presenter.Result
  alias Ixway.Query.Spec
  alias IxwayWeb.AskChart

  defp result(columns, rows) do
    {:ok, spec} = Spec.parse(%{"from" => "requests"})

    %Result{
      result_id: "r1",
      entity: :requests,
      spec: spec,
      columns: columns,
      rows: rows,
      shape: :table,
      truncated: false,
      elapsed_ms: 1,
      row_count: length(rows)
    }
  end

  defp column(name, kind, type, unit \\ nil),
    do: %{name: name, kind: kind, type: type, unit: unit, field: nil}

  defp chart(type, x, y, series \\ nil),
    do: %{result_id: "r1", type: type, x: x, y: y, series: series, title: nil, unit: :usd}

  test "a bar draws one row per label, valued from the result" do
    result =
      result(
        [column("model", :dimension, :string), column("spend", :measure, :decimal, :usd)],
        [%{"model" => "opus", "spend" => "4.00"}, %{"model" => "haiku", "spend" => "0.50"}]
      )

    html =
      render_component(&AskChart.chart/1,
        id: "c",
        chart: chart("bar", "model", "spend"),
        result: result
      )

    assert html =~ "opus"
    assert html =~ "$4.00"
    assert html =~ "haiku"
    assert html =~ "$0.50"
  end

  test "a line draws one polyline per series value over the time column" do
    result =
      result(
        [
          column("time", :time, :timestamp),
          column("model", :dimension, :string),
          column("count", :measure, :integer, :count)
        ],
        [
          %{"time" => "2026-09-01T00:00:00Z", "model" => "opus", "count" => 3},
          %{"time" => "2026-09-01T01:00:00Z", "model" => "opus", "count" => 5},
          %{"time" => "2026-09-01T00:00:00Z", "model" => "haiku", "count" => 1}
        ]
      )

    html =
      render_component(&AskChart.chart/1,
        id: "c",
        chart: %{chart("line", "time", "count", "model") | unit: :count},
        result: result
      )

    assert length(Regex.scan(~r/<polyline/, html)) == 2
    assert html =~ "opus"
    assert html =~ "haiku"
  end

  test "a table shows the named columns only, in the order the chart names them" do
    result =
      result(
        [
          column("model", :dimension, :string),
          column("spend", :measure, :decimal, :usd),
          column("count", :measure, :integer, :count)
        ],
        [%{"model" => "opus", "spend" => "4.00", "count" => 2}]
      )

    html =
      render_component(&AskChart.chart/1,
        id: "c",
        chart: chart("table", "spend", "model"),
        result: result
      )

    headers =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[role=columnheader]")
      |> Enum.map(&(LazyHTML.text(&1) |> String.trim()))

    # Reader-facing headers; the schema names stay the row keys.
    assert headers == ["Spend", "Model"]
    refute html =~ ">count<"
  end

  # A card used to print "4.00" and "1234567" with no unit at all.
  test "cards and a timeline read their values through the shared formatters" do
    result =
      result(
        [
          column("time", :time, :timestamp),
          column("spend", :measure, :decimal, :usd),
          column("tokens", :measure, :integer, :tokens)
        ],
        [%{"time" => "2026-09-01T00:00:00Z", "spend" => "1234.5", "tokens" => 1_234_567}]
      )

    for type <- ["cards", "timeline"] do
      money =
        render_component(&AskChart.chart/1,
          id: "c",
          chart: chart(type, "time", "spend"),
          result: result
        )

      assert money =~ "$1,234.50"
      # The instant is the reader's zone, not the raw ISO text.
      assert money =~ ~s(<time)
      refute money =~ ">2026-09-01T00:00:00Z<"

      tokens =
        render_component(&AskChart.chart/1,
          id: "c",
          chart: %{chart(type, "time", "tokens") | unit: :tokens},
          result: result
        )

      assert tokens =~ "1,234,567"
    end
  end
end
