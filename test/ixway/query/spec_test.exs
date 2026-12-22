defmodule Ixway.Query.SpecTest do
  @moduledoc """
  The grammar of the spec is the allowlist: every worked example in the
  query design parses, every unknown name is a problem with a path, and an
  injection string in any value position is a value.
  """

  use ExUnit.Case, async: true

  alias Ixway.Query.{Filter, Planner, Problem, Scope, Spec}

  @examples [
    %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "group_by" => [%{"time" => "day"}, "model"],
      "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}],
      "order_by" => [%{"time" => "asc"}],
      "shape" => "timeseries"
    },
    %{
      "from" => "requests",
      "time_range" => %{"last" => "1d"},
      "group_by" => [%{"time" => "hour"}, "backend"],
      "aggregate" => [%{"error_rate" => true}, %{"count" => true}],
      "shape" => "timeseries"
    },
    %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "where" => %{
        "and" => [%{"key" => %{"eq" => "claude-code"}}, %{"stream" => %{"eq" => true}}]
      },
      "group_by" => ["model"],
      "aggregate" => [%{"p50" => "ttft_ms"}, %{"p95" => "ttft_ms"}, %{"count" => true}],
      "order_by" => [%{"p95_ttft_ms" => "desc"}],
      "shape" => "bar"
    }
  ]

  test "the worked examples parse and round-trip through to_map/1" do
    for example <- @examples do
      assert {:ok, spec} = Spec.parse(example)
      assert {:ok, ^spec} = spec |> Spec.to_map() |> Spec.parse()
    end
  end

  test "atom keys and atom values are read the same as strings" do
    assert {:ok, spec} =
             Spec.parse(%{
               from: :requests,
               time_range: %{last: "7d"},
               group_by: [%{time: :day}],
               aggregate: [%{count: true}],
               order_by: [%{time: :desc}]
             })

    assert spec.group_by == [{:time, :day}]
    assert spec.order_by == [{"time", :desc}]
  end

  test "analytical queries cannot read operator Intelligence check receipts" do
    assert {:error, [%Problem{path: "from"}]} =
             Spec.parse(%{"from" => "intelligence_connection_checks"})
  end

  test "`last` is sugar over the filter's presets and anything else is named" do
    assert {:ok, %{filter: %Filter{time_range: %{window: :month}}}} =
             Spec.parse(%{"from" => "requests", "time_range" => %{"last" => "30d"}})

    assert {:error, [%Problem{path: "time_range", message: message}]} =
             Spec.parse(%{"from" => "requests", "time_range" => %{"last" => "13d"}})

    assert message =~ "1d/1h/24h/30d/7d/90d"
  end

  test "a calendar window is spelled by name, as `last` or as `window`" do
    for name <- ~w(today yesterday this_week last_week this_month last_month) do
      window = String.to_existing_atom(name)

      assert {:ok, %{filter: %Filter{time_range: %{window: ^window}}}} =
               Spec.parse(%{"from" => "requests", "time_range" => %{"last" => name}})

      assert {:ok, %{filter: %Filter{time_range: %{window: ^window}}}} =
               Spec.parse(%{"from" => "requests", "time_range" => %{"window" => name}})

      assert name in Spec.last_presets()
    end
  end

  test "`365d` is gone: the query surface caps a window at 90 days, so it never ran" do
    refute "365d" in Spec.last_presets()

    assert {:error, [%Problem{path: "time_range"}]} =
             Spec.parse(%{"from" => "requests", "time_range" => %{"last" => "365d"}})
  end

  test "each unknown name is a problem at its own path" do
    assert {:error, problems} =
             Spec.parse(%{
               "from" => "requests",
               "where" => %{"nope" => %{"eq" => 1}},
               "group_by" => [%{"time" => "century"}, "nope"],
               "aggregate" => [
                 %{"sum" => "nope"},
                 %{"p95" => "cost_provenance"},
                 %{"median" => "ttft_ms"}
               ],
               "order_by" => [%{"x" => "asc"}, %{"model" => "sideways"}],
               "limit" => -1,
               "shape" => "sparkline",
               "extra" => 1
             })

    paths = problems |> Enum.map(& &1.path) |> Enum.sort()

    assert paths == [
             "aggregate[0]",
             "aggregate[1]",
             "aggregate[2]",
             "extra",
             "group_by[0]",
             "group_by[1]",
             "limit",
             "order_by[0]",
             "order_by[1]",
             "shape",
             "where.nope"
           ]
  end

  test "prose is never a group key" do
    assert {:error, [%Problem{path: "group_by[0]", message: message}]} =
             Spec.parse(%{
               "from" => "sessions",
               "group_by" => ["purpose"],
               "aggregate" => [%{"count" => true}]
             })

    assert message =~ "prose"

    assert {:ok, _} =
             Spec.parse(%{
               "from" => "sessions",
               "where" => %{"purpose" => %{"contains" => "login"}}
             })
  end

  test "an unknown entity is the only problem reported, since nothing else can be checked" do
    assert {:error, [%Problem{path: "from", message: message}]} =
             Spec.parse(%{"from" => "users", "extra" => 1})

    assert message =~ "requests, sessions, spend, turns, keys, projects, agents"
    assert {:error, [%Problem{path: "from"}]} = Spec.parse(%{})
    assert {:error, [%Problem{path: ""}]} = Spec.parse("select *")
  end

  test "an aggregation a measure does not declare is refused" do
    assert {:error, [%Problem{path: "aggregate[0]", message: message}]} =
             Spec.parse(%{"from" => "requests", "aggregate" => [%{"p99" => "cost_usd"}]})

    assert message =~ "cost_usd accepts sum, avg, p50, p95, max"
  end

  test "order_by names result columns only" do
    assert {:error, [%Problem{path: "order_by[0]", message: message}]} =
             Spec.parse(%{
               "from" => "requests",
               "group_by" => ["model"],
               "aggregate" => [%{"count" => true}],
               "order_by" => [%{"cost_usd" => "desc"}]
             })

    assert message =~ "one of model, count"

    # Ungrouped, any queryable field.
    assert {:ok, _} = Spec.parse(%{"from" => "requests", "order_by" => [%{"cost_usd" => "desc"}]})
  end

  describe "injection strings are values" do
    @strings [
      "'; DROP TABLE gateway_requests; --",
      "model) OR 1=1 --",
      "$1; SELECT 1",
      "\"; DROP VIEW ixq_requests; --"
    ]

    test "in a where value they reach SQL only as a parameter" do
      for s <- @strings do
        assert {:ok, spec} =
                 Spec.parse(%{"from" => "requests", "where" => %{"model" => %{"eq" => s}}})

        {:ok, plan} = Planner.plan(spec, Scope.universal())
        {sql, params} = Planner.to_sql(plan)
        refute sql =~ s
        assert s in params
      end
    end

    test "in a field, operator, aggregation, grain or alias position they are refused" do
      for s <- @strings do
        assert {:error, [%Problem{path: "where." <> _}]} =
                 Spec.parse(%{"from" => "requests", "where" => %{s => %{"eq" => "x"}}})

        assert {:error, [%Problem{path: "where.model"}]} =
                 Spec.parse(%{"from" => "requests", "where" => %{"model" => %{s => "x"}}})

        assert {:error, [%Problem{path: "group_by[0]"}]} =
                 Spec.parse(%{"from" => "requests", "group_by" => [s]})

        assert {:error, [%Problem{path: "group_by[0]"}]} =
                 Spec.parse(%{"from" => "requests", "group_by" => [%{"time" => s}]})

        assert {:error, [%Problem{path: "aggregate[0]"}]} =
                 Spec.parse(%{"from" => "requests", "aggregate" => [%{s => "cost_usd"}]})

        assert {:error, [%Problem{path: "aggregate[0]"}]} =
                 Spec.parse(%{"from" => "requests", "aggregate" => [%{"sum" => s}]})

        assert {:error, [%Problem{path: "aggregate[0].as"}]} =
                 Spec.parse(%{
                   "from" => "requests",
                   "aggregate" => [%{"sum" => "cost_usd", "as" => s}]
                 })

        assert {:error, [%Problem{path: "from"}]} = Spec.parse(%{"from" => s})
      end
    end
  end
end
