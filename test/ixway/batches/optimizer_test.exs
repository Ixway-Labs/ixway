defmodule Ixway.Batches.OptimizerTest do
  use ExUnit.Case, async: true
  alias Ixway.Batches.Optimizer

  test "joint placement protects urgent work and improves a feasible greedy baseline" do
    # Flexible A consumes cheap capacity first under FIFO, forcing urgent B
    # into its expensive window. Ordering B first fits both in cheap capacity.
    a = job("a", [plan(0, 10, 1, 5), plan(10, 30, 1, 5)], 40)
    b = job("b", [plan(0, 5, 1, 5), plan(5, 30, 10, 5)], 40)
    result = Optimizer.choose([a, b], 0, [], %{"cloud" => 1})
    assert result["b"]["start"] == 0
    assert result["a"]["joint_objective"] == 2
    assert result["a"]["baseline_objective"] == 11
    assert result == Optimizer.choose([a, b], 0, [], %{"cloud" => 1})
  end

  test "fixed running reservations and deadline margins survive reordering" do
    jobs = [job("a", [plan(0, 30, 1, 5)], 40), job("b", [plan(0, 30, 1, 5)], 40)]
    fixed = [%{"start" => 0, "finish" => 10, "backends" => ["cloud"]}]
    placements = Optimizer.choose(jobs, 0, fixed, %{"cloud" => 1})
    assert Enum.all?(placements, fn {_, d} -> d["start"] >= 10 and d["finish"] <= 35 end)
    assert placements["a"]["finish"] <= placements["b"]["start"]
  end

  defp job(id, plans, deadline),
    do: %{id: id, plans: Enum.map(plans, &{:ok, &1}), input: 1, output: 1, deadline: deadline}

  defp plan(left, right, cost, duration),
    do: %{
      "valid_from" => left,
      "valid_until" => right,
      "generation" => "#{left}-#{cost}",
      "signature" => "test",
      "facts" => [],
      "latency_usd_per_second" => 0,
      "buckets" => [
        %{
          "priority" => "batch",
          "input" => 10,
          "output" => 10,
          "scores" => [
            %{
              "latency_ms" => duration * 1000,
              "cost_usd" => cost,
              "target" => %{"backend" => "cloud", "model" => "m"}
            }
          ]
        }
      ]
    }
end
