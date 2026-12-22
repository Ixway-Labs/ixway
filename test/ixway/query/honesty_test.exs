defmodule Ixway.Query.HonestyTest do
  @moduledoc """
  The honesty rules of Ixway.Query.Model.Surface on the query surface:
  every published measure carries a basis and an additivity, `describe`
  publishes them without breaking its old keys, and a spec that would sum,
  stack or share an axis dishonestly is a `Problem` before it is SQL. The
  window cap is the same kind of rule: 90 days over raw rows, 400 over rollups.
  """

  use Ixway.DataCase, async: true

  alias Ixway.Query.{Honesty, Model, Planner, Problem, Scope, Spec, Viz}
  alias Ixway.Query.Model.Surface

  @now ~U[2026-10-15 12:00:00Z]
  @bases ~w(settled counterfactual partition weights label_count non_additive)a
  @additivities ~w(sum share_of_parent within_type none)a

  defp spec!(map) do
    {:ok, spec} = Spec.parse(Map.put_new(map, "time_range", %{"last" => "7d"}))
    spec
  end

  defp requests(aggregate, extra \\ %{}),
    do: spec!(Map.merge(%{"from" => "requests", "aggregate" => aggregate}, extra))

  describe "the measure registry" do
    test "every measure of every entity names a basis and an additivity" do
      for entity <- Model.published(), m <- Model.measures(entity) do
        assert m.basis in @bases, "#{entity}.#{m.name} basis #{inspect(m.basis)}"
        assert m.additivity in @additivities, "#{entity}.#{m.name} additivity"
        # The two agree: nothing is a non-additive basis and summable, or the reverse.
        assert m.basis == :non_additive == (m.additivity == :none),
               "#{entity}.#{m.name} is #{m.basis}/#{m.additivity}"

        if m.additivity == :share_of_parent and m.parent,
          do: assert(Model.measure(entity, m.parent), "#{entity}.#{m.name} parent exists")
      end
    end

    test "the Measures table: money settled, saving counterfactual, waste a partition" do
      basis = fn entity, name ->
        Model.measure(entity, name) |> Map.take([:basis, :additivity])
      end

      assert basis.(:requests, :cost_usd) == %{basis: :settled, additivity: :sum}
      assert basis.(:requests, :saving_usd) == %{basis: :counterfactual, additivity: :sum}
      assert basis.(:spend, :baseline_cost_usd) == %{basis: :counterfactual, additivity: :sum}

      assert basis.(:requests, :replay_overpay_usd) ==
               %{basis: :partition, additivity: :share_of_parent}

      assert basis.(:requests, :ttft_ms) == %{basis: :non_additive, additivity: :none}
      assert basis.(:requests, :error_rate) == %{basis: :non_additive, additivity: :none}
      assert basis.(:turns, :attributed_tokens) == %{basis: :weights, additivity: :sum}
      assert basis.(:org_units, :members) == %{basis: :label_count, additivity: :within_type}
    end

    test "count is a label count within its type on label-shaped entities, settled elsewhere" do
      for entity <- [:outputs, :work_products, :agents],
          do:
            assert(
              Surface.count_basis(entity) == %{basis: :label_count, additivity: :within_type}
            )

      assert Surface.count_basis(:requests) == %{basis: :settled, additivity: :sum}
      assert Surface.count_basis(:spend) == %{basis: :settled, additivity: :sum}
    end

    test "describe adds basis and additivity and keeps every old key" do
      entities = Model.describe().entities
      requests = Enum.find(entities, &(&1.name == :requests))
      cost = Enum.find(requests.measures, &(&1.name == :cost_usd))

      # The old keys, unchanged ...
      assert %{unit: :usd, aggregations: aggs, description: _} = cost
      assert :sum in aggs
      # ... and the new ones beside them.
      assert cost.basis == :settled
      assert cost.additivity == :sum

      count = Enum.find(requests.measures, &(&1.name == :count))
      assert %{unit: :count, aggregations: [:count], basis: :settled, additivity: :sum} = count

      outputs = Enum.find(entities, &(&1.name == :outputs))
      count = Enum.find(outputs.measures, &(&1.name == :count))
      assert count.basis == :label_count and count.additivity == :within_type

      assert Enum.find(entities, &(&1.name == :spend)).rollup_served
      refute requests.rollup_served
    end
  end

  describe "refusals" do
    test "a pie of a non-additive measure is refused, a pie of a sum is not" do
      pie = %{"group_by" => ["model"], "shape" => "pie"}

      assert {:error, [%Problem{path: "aggregate[0]", message: message}]} =
               pie
               |> Map.put("aggregate", [%{"p95" => "ttft_ms"}])
               |> requests_pie()
               |> Honesty.check()

      assert message =~ "cannot be summed or stacked"

      assert :ok =
               pie
               |> Map.put("aggregate", [%{"sum" => "cost_usd"}])
               |> requests_pie()
               |> Honesty.check()

      # An average of an additive measure is still not a sum.
      assert {:error, [%Problem{}]} =
               pie
               |> Map.put("aggregate", [%{"avg" => "cost_usd"}])
               |> requests_pie()
               |> Honesty.check()

      # A ratio the planner is asked to chart as a pie.
      assert {:error, [%Problem{}]} =
               pie
               |> Map.put("aggregate", [%{"error_rate" => true}])
               |> requests_pie()
               |> Honesty.check()
    end

    defp requests_pie(map),
      do: requests(Map.fetch!(map, "aggregate"), Map.delete(map, "aggregate"))

    test "two bases of one unit in one spec are refused; unrelated units are not" do
      mixed = requests([%{"sum" => "cost_usd"}, %{"sum" => "saving_usd"}])

      assert {:error, [%Problem{path: "aggregate[1]", message: message}]} = Honesty.check(mixed)
      assert message =~ "settled"
      assert message =~ "counterfactual"
      assert message =~ "usd"

      # Money beside tokens beside a count beside a latency: four units, four axes.
      assert :ok =
               requests([
                 %{"sum" => "cost_usd"},
                 %{"sum" => "input_tokens"},
                 %{"count" => true},
                 %{"p95" => "ttft_ms"}
               ])
               |> Honesty.check()

      # Tokens too: billed input beside the tokens shaping saved.
      assert {:error, [%Problem{path: "aggregate[1]"}]} =
               requests([%{"sum" => "input_tokens"}, %{"sum" => "shape_tokens_saved"}])
               |> Honesty.check()
    end

    test "a partition is allowed only as a share of its parent" do
      alone = requests([%{"sum" => "replay_overpay_usd"}])

      assert {:error, [%Problem{path: "aggregate[0]", message: message}]} = Honesty.check(alone)
      assert message =~ "part of cost_usd"

      # With the parent beside it the pair reads as a share, and is the one
      # cross-basis pairing rule 2 admits.
      assert :ok =
               requests([%{"sum" => "replay_overpay_usd"}, %{"sum" => "cost_usd"}])
               |> Honesty.check()

      # A partition summed beside a sibling of another parent is still refused.
      assert {:error, _} =
               requests([
                 %{"sum" => "replay_overpay_usd"},
                 %{"sum" => "cost_usd"},
                 %{"sum" => "saving_usd"}
               ])
               |> Honesty.check()
    end

    test "the planner runs the check before any SQL" do
      assert {:error, [%Problem{message: message}]} =
               Planner.plan(requests([%{"sum" => "replay_tokens"}]), Scope.universal(), now: @now)

      assert message =~ "part of input_tokens"
    end

    test "unit_depth wants a unit key and additive aggregates" do
      base = %{"from" => "requests", "group_by" => ["org_unit"], "unit_depth" => 1}

      assert {:ok, spec} = Spec.parse(Map.put(base, "aggregate", [%{"sum" => "cost_usd"}]))
      assert spec.unit_depth == 1
      assert Spec.to_map(spec)["unit_depth"] == 1
      assert :ok = Honesty.check(spec)

      {:ok, ratio} = Spec.parse(Map.put(base, "aggregate", [%{"p95" => "ttft_ms"}]))
      assert {:error, [%Problem{path: "unit_depth"}]} = Honesty.check(ratio)

      assert {:error, [%Problem{path: "unit_depth"}]} =
               Spec.parse(%{"from" => "requests", "group_by" => ["model"], "unit_depth" => 1})

      assert {:error, [%Problem{path: "unit_depth"}]} = Spec.parse(Map.put(base, "unit_depth", 0))
    end
  end

  describe "the window cap" do
    defp window(entity, days, opts \\ []) do
      spec =
        Spec.parse(%{
          "from" => entity,
          "aggregate" => [%{"count" => true}],
          "time_range" => %{
            "from" => DateTime.to_iso8601(DateTime.add(@now, -days, :day)),
            "to" => DateTime.to_iso8601(@now)
          }
        })
        |> elem(1)

      Planner.plan(spec, Scope.universal(), [now: @now] ++ opts)
    end

    test "raw-row entities stay at 90 days and the problem names the cap" do
      assert {:ok, _} = window("requests", 90)

      assert {:error, [%Problem{path: "time_range", message: message}]} = window("requests", 91)
      assert message =~ "90-day maximum"
      assert message =~ "400"
    end

    test "an entity read from rollups may span 400 days, no more" do
      assert {:ok, _} = window("spend", 400)
      assert {:error, [%Problem{message: message}]} = window("spend", 401)
      assert message =~ "400-day maximum"
    end

    test "the operator's own cap still applies above 400" do
      assert {:ok, _} = window("requests", 120, max_window_days: 120)
      assert {:error, [%Problem{}]} = window("spend", 450, max_window_days: 120)
      assert {:ok, _} = window("spend", 450, max_window_days: 500)
    end

    test "describe states the cap" do
      limits = Ixway.Query.describe().limits
      assert limits.max_window_days == 90
      assert limits.rollup_max_window_days == 400
      assert limits.window_cap_note =~ "rollup"
    end
  end

  describe "Query.choose_viz/2" do
    test "a time key alone is a line; a stack only for additive series" do
      by_time = requests([%{"sum" => "cost_usd"}], %{"group_by" => [%{"time" => "day"}]})
      assert Ixway.Query.choose_viz(by_time, :auto) == {:ok, :line}

      stacked =
        requests([%{"sum" => "cost_usd"}], %{"group_by" => [%{"time" => "day"}, "model"]})

      assert Ixway.Query.choose_viz(stacked, :auto) == {:ok, :stacked}
      assert Ixway.Query.choose_viz(stacked, "stacked") == {:ok, :stacked}

      latency =
        requests([%{"p95" => "ttft_ms"}], %{"group_by" => [%{"time" => "day"}, "model"]})

      assert Ixway.Query.choose_viz(latency, :auto) == {:ok, :line}
    end

    test "never a stacked or donut chart of a non-additive measure" do
      latency =
        requests([%{"p95" => "ttft_ms"}], %{"group_by" => [%{"time" => "day"}, "model"]})

      assert {:error, %Problem{path: "viz", message: m}} =
               Ixway.Query.choose_viz(latency, :stacked)

      assert m =~ "p95_ttft_ms"

      ratio = requests([%{"error_rate" => true}], %{"group_by" => ["model"]})
      assert {:error, %Problem{}} = Ixway.Query.choose_viz(ratio, :donut)
      assert {:ok, :bar} = Ixway.Query.choose_viz(ratio, :auto)

      # An average of an additive measure is not a sum either.
      avg = requests([%{"avg" => "cost_usd"}], %{"group_by" => ["model"], "shape" => "bar"})
      assert {:error, %Problem{}} = Ixway.Query.choose_viz(avg, "donut")
    end

    test "one key: a pie-shaped sum is a donut, anything else a bar; no key is a table" do
      pie = requests([%{"sum" => "cost_usd"}], %{"group_by" => ["model"], "shape" => "pie"})
      assert Ixway.Query.choose_viz(pie, :auto) == {:ok, :donut}

      bar = requests([%{"sum" => "cost_usd"}], %{"group_by" => ["model"], "shape" => "bar"})
      assert Ixway.Query.choose_viz(bar, :auto) == {:ok, :bar}

      stat = requests([%{"count" => true}], %{"shape" => "stat"})
      assert Ixway.Query.choose_viz(stat, :auto) == {:ok, :table}

      two = requests([%{"count" => true}], %{"group_by" => ["model", "backend"]})
      assert Ixway.Query.choose_viz(two, :auto) == {:ok, :table}
    end

    test "an impossible or unknown request is a problem, a table request always holds" do
      bar = requests([%{"count" => true}], %{"group_by" => ["model"]})

      assert {:error, %Problem{path: "viz"}} = Ixway.Query.choose_viz(bar, :line)
      assert {:error, %Problem{path: "viz"}} = Ixway.Query.choose_viz(bar, "stacked")
      assert {:error, %Problem{path: "viz"}} = Ixway.Query.choose_viz(bar, "sparkles")
      assert {:ok, :table} = Ixway.Query.choose_viz(bar, "table")
      assert Viz.vizzes() == ~w(auto line stacked bar donut table)a
    end
  end
end
