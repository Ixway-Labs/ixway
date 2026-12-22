defmodule Ixway.Query.UnpricedCountTest do
  @moduledoc """
  The planner adds the unpriced count beside summed money.

  SQL's `sum` skips a null and an unpriced request's `cost_usd` is null, so
  "What each model cost this week" used to leave the product — on screen
  and as CSV — as a total quietly smaller than the spend it named, with no
  column saying so. These hold the planner to adding that column, to adding
  it without disturbing the spec's own columns or its chart, and to adding
  it only where a null means unpriced.
  """

  use ExUnit.Case, async: true

  @moduletag :regression

  alias Ixway.Query.{Planner, Presenter, Scope, Spec}
  alias IxwayWeb.ExploreStarters

  @now ~U[2026-08-28 12:00:00Z]
  @opts [now: @now, max_window_days: 90, row_cap: 1_000]

  defp plan!(map) do
    {:ok, spec} = Spec.parse(map)
    {:ok, plan} = Planner.plan(spec, Scope.universal(), @opts)
    plan
  end

  defp names(plan), do: Enum.map(plan.columns, & &1.name)

  test "summed saving and baseline on requests each get their unpriced count, after the spec's own" do
    plan =
      plan!(%{
        "from" => "requests",
        "group_by" => ["model"],
        "aggregate" => [
          %{"sum" => "saving_usd"},
          %{"count" => true},
          %{"sum" => "baseline_cost_usd"}
        ]
      })

    assert names(plan) == [
             "model",
             "sum_saving_usd",
             "count",
             "sum_baseline_cost_usd",
             "unpriced_saving_usd",
             "unpriced_baseline_cost_usd"
           ]

    assert %{kind: :measure, unit: :count, coverage: "sum_saving_usd"} =
             Enum.find(plan.columns, &(&1.name == "unpriced_saving_usd"))

    {sql, _params} = Planner.to_sql(plan)
    assert sql =~ "count(*) FILTER (WHERE"
    assert sql =~ "IS NULL"
  end

  test "a measure whose null is not unpriced gets no count" do
    plan =
      plan!(%{
        "from" => "requests",
        "group_by" => ["model"],
        "aggregate" => [%{"sum" => "input_tokens"}, %{"count" => true}]
      })

    assert names(plan) == ["model", "sum_input_tokens", "count"]
  end

  test "the same measure aggregated twice is counted once" do
    plan =
      plan!(%{
        "from" => "requests",
        "aggregate" => [%{"sum" => "cost_usd"}, %{"avg" => "cost_usd"}]
      })

    assert Enum.count(plan.columns, &(&1.name == "unpriced_cost_usd")) == 1
  end

  test "a column the spec already names that way is the spec's own" do
    plan =
      plan!(%{
        "from" => "requests",
        "aggregate" => [
          %{"sum" => "cost_usd"},
          %{"count" => true, "as" => "unpriced_cost_usd"}
        ]
      })

    assert names(plan) == ["sum_cost_usd", "unpriced_cost_usd"]
    refute Enum.any?(plan.columns, &Map.has_key?(&1, :coverage))
  end

  test "the hourly rollup counts its unpriced requests from its own column" do
    plan =
      plan!(%{
        "from" => "spend",
        "group_by" => ["model"],
        "aggregate" => [%{"sum" => "cost_usd"}]
      })

    assert names(plan) == ["model", "sum_cost_usd", "unpriced_cost_usd"]
    {sql, _params} = Planner.to_sql(plan)
    assert sql =~ ~r/coalesce\(sum\(\w+\."unpriced"\), 0\)/
  end

  test "the count does not cost the question its chart" do
    plan =
      plan!(%{
        "from" => "requests",
        "group_by" => ["model"],
        "aggregate" => [%{"sum" => "cost_usd"}],
        "shape" => "bar"
      })

    run = %{
      plan: plan,
      rows: [%{"model" => "m", "sum_cost_usd" => Decimal.new("1.5"), "unpriced_cost_usd" => 2}],
      result_id: "r",
      truncated: false,
      more: false,
      elapsed_ms: 0
    }

    result = Presenter.present(run)
    assert result.shape == :bar
    assert [%{"unpriced_cost_usd" => 2}] = result.rows

    assert %{coverage: "sum_cost_usd"} =
             Presenter.to_map(result).columns |> Enum.find(&(&1.name == "unpriced_cost_usd"))
  end

  test "the spend starters answer with the unpriced count beside every summed cost" do
    summing =
      for starter <- ExploreStarters.all(),
          %{"sum" => "cost_usd"} <- starter.spec["aggregate"],
          do: starter

    assert "spend-by-model" in Enum.map(summing, & &1.id)

    for starter <- summing do
      {:ok, spec} = Spec.parse(starter.spec)

      {:ok, plan} =
        Planner.plan(spec, Scope.universal(), Keyword.put(@opts, :max_window_days, 400))

      assert "unpriced_cost_usd" in names(plan), "#{starter.id} drops unpriced requests silently"
    end
  end
end
