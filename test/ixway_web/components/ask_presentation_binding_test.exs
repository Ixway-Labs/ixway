defmodule IxwayWeb.AskPresentationBindingTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Ixway.Ask.Tools
  alias Ixway.Query.{Presenter.Result, Scope, Spec}
  alias IxwayWeb.AskChart

  defp held do
    {:ok, spec} = Spec.parse(%{"from" => "outputs"})

    %Result{
      result_id: "held",
      entity: :outputs,
      spec: spec,
      shape: :table,
      columns: [
        column("when", :timestamp),
        column("title", :string),
        column("kind", :string),
        column("count", :integer)
      ],
      rows: [
        %{"when" => "2026-10-02T00:00:00Z", "title" => "Later", "kind" => "commit", "count" => 3},
        %{"when" => "2026-10-01T00:00:00Z", "title" => "Earlier", "kind" => "push", "count" => 2}
      ],
      row_count: 2,
      truncated: false,
      elapsed_ms: 1
    }
  end

  defp column(name, type), do: %{name: name, type: type, kind: :dimension, unit: nil, field: nil}

  defp binding(type, x, y, series \\ nil),
    do: %{
      "result_id" => "held",
      "type" => type,
      "x" => x,
      "y" => y,
      "series" => series,
      "title" => nil
    }

  test "new displays require held IDs and real typed columns" do
    opts = %{scope: Scope.universal(), results: %{"held" => held()}}

    for args <- [
          binding("cards", "title", "kind"),
          binding("timeline", "when", "title"),
          binding("comparison", "title", "count", "kind")
        ] do
      assert {:ok, _, %{chart: chart}} = Tools.execute(:render_chart, args, opts)

      html =
        render_component(&AskChart.chart/1, id: "ask-drawer-bound", chart: chart, result: held())

      assert html =~ "Earlier"
      assert html =~ "Later"
      assert html =~ "ask-drawer-bound"
    end

    assert {:error, _, _} =
             Tools.execute(
               :render_chart,
               %{binding("cards", "title", "kind") | "result_id" => "forged"},
               opts
             )

    assert {:error, _, _} =
             Tools.execute(:render_chart, binding("timeline", "title", "kind"), opts)

    assert {:error, _, _} =
             Tools.execute(:render_chart, binding("cards", "missing", "kind"), opts)

    assert {:error, _, _} =
             Tools.execute(:render_chart, binding("comparison", "title", "count"), opts)

    assert {:error, _, _} =
             Tools.execute(:render_chart, binding("comparison", "title", "kind", "when"), opts)
  end

  test "timeline orders only the held records by their bound clock" do
    assert {:ok, _, %{chart: chart}} =
             Tools.execute(:render_chart, binding("timeline", "when", "title"), %{
               scope: Scope.universal(),
               results: %{"held" => held()}
             })

    html = render_component(&AskChart.chart/1, id: "timeline", chart: chart, result: held())
    [_, before, after_text] = Regex.run(~r/(Earlier).*?(Later)/s, html)
    assert before == "Earlier"
    assert after_text == "Later"
  end
end
