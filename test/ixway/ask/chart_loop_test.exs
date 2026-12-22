defmodule Ixway.Ask.ChartLoopTest do
  @moduledoc """
  `render_chart` end to end through Lemieux (ADR-0138): the model names a
  `result_id` the query surface minted in this conversation, and the chart
  is kept against it — the loop never holds a number the model supplied.
  A `QueryCase` because the chart needs a result with rows, and the query
  repo reads only what the primary committed.
  """

  use Ixway.QueryCase, async: false

  alias Ixway.Ask.Loop
  alias Ixway.AskStubBackend

  @spend %{
    "from" => "requests",
    "time_range" => %{"last" => "7d"},
    "group_by" => ["model"],
    "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}]
  }

  setup do
    seed_corpus()
    :ok
  end

  # The result_id the loop just returned, read from the transcript the way
  # a model reads it.
  defp last_result_id(request) do
    request.entries
    |> Enum.filter(&(&1.type == :tool_result))
    |> List.last()
    |> then(&Jason.decode!(&1.payload["output"])["result_id"])
  end

  test "a chart binds to the result the question holds, and the page draws that result's rows" do
    provider =
      AskStubBackend.provider([
        {:tool_call, "run_query", %{"query" => @spend}},
        fn request ->
          {:tool_call, "render_chart",
           %{
             "result_id" => last_result_id(request),
             "type" => "bar",
             "x" => "model",
             "y" => "spend",
             "title" => "Spend by model"
           }}
        end,
        {:text, ["Opus leads spend; the chart shows it."]}
      ])

    outcome = ask(provider)

    assert outcome.outcome == "answered"

    assert [%{name: "run_query", ok: true, result_id: id}, chart_call] = outcome.tool_calls
    assert %{name: "render_chart", ok: true, chart: chart, result_id: nil} = chart_call
    assert chart.result_id == id
    assert %{type: "bar", x: "model", y: "spend", unit: :usd} = chart
    assert chart.spec["from"] == "requests"
    # The rows the page draws are the query's, held under that id.
    assert Map.has_key?(outcome.results, id)
    assert Enum.map(outcome.results[id].rows, & &1["model"]) |> Enum.sort() == ["haiku", "opus"]
  end

  test "a chart does not spend the data budget" do
    # Two data calls allowed. Were the chart a third data call, the second
    # query would arrive on a turn with no tools and never run.
    provider =
      AskStubBackend.provider([
        {:tool_call, "run_query", %{"query" => @spend}},
        fn request ->
          {:tool_call, "render_chart",
           %{
             "result_id" => last_result_id(request),
             "type" => "table",
             "x" => "model",
             "y" => "spend"
           }}
        end,
        {:tool_call, "run_query", %{"query" => @spend}},
        {:text, ["Done."]}
      ])

    outcome = ask(provider, max_tool_calls: 2)

    assert Enum.count(outcome.tool_calls, &(&1.name == "run_query" and &1.ok)) == 2
    assert Enum.count(outcome.tool_calls, &(&1.name == "render_chart" and &1.ok)) == 1
  end

  defp ask(provider, limits \\ []) do
    Loop.run("Where did spend go?",
      config: %{
        model: "ask-stub-model",
        backend_id: "stub",
        mode: :tools,
        limits:
          Map.merge(
            %{max_cost_usd: 5.0, max_tool_calls: 8, max_iterations: 12, result_row_cap: 200},
            Map.new(limits)
          )
      },
      provider: provider,
      scope: Scope.universal(),
      record: false
    )
  end
end
