defmodule Ixway.Shape.QualityGateTest do
  @moduledoc """
  `Quality.cleared?/2`: the store-layer gate a lossy family has to pass —
  committed evidence that cost per solved task held or improved. Absent,
  unmeasured, or regressed evidence is not a pass.
  """

  use ExUnit.Case, async: true

  alias Ixway.Shape.Quality

  defp manifest(runs) do
    path = Path.join(System.tmp_dir!(), "quality-gate-#{System.unique_integer([:positive])}.json")
    File.write!(path, Jason.encode!(%{"runs" => runs}))
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp run(overrides) do
    Map.merge(
      %{
        "families" => ["sampling"],
        "cost_per_solved_task_delta_pct" => -2.5,
        "solved_delta" => 0,
        "tasks" => 44,
        "manifest" => "ixbench/manifests/x.json",
        "ran_at" => "2026-08-22T10:00:00Z"
      },
      overrides
    )
  end

  test "a run that held or improved cost per solved task clears the family" do
    assert Quality.cleared?(:sampling, manifest([run(%{})]))
    assert Quality.cleared?("sampling", manifest([run(%{"cost_per_solved_task_delta_pct" => 0})]))
  end

  test "with an interval, held means the CI does not exclude zero on the wrong side" do
    # A positive point estimate whose interval reaches below zero holds
    # (for example +3.45 with an interval of [-47 … +62]); one whose whole
    # interval sits above zero is a measured regression.
    held =
      run(%{
        "cost_per_solved_task_delta_pct" => 3.45,
        "cost_per_solved_task_delta_ci_pct" => [-47.07, 61.65]
      })

    worse =
      run(%{
        "cost_per_solved_task_delta_pct" => 12.0,
        "cost_per_solved_task_delta_ci_pct" => [2.1, 30.0]
      })

    assert Quality.cleared?(:sampling, manifest([held]))
    refute Quality.cleared?(:sampling, manifest([worse]))
    # Fewer solved tasks in the point count is the report's CI to judge, not this gate's.
    assert Quality.cleared?(:sampling, manifest([Map.put(held, "solved_delta", -2)]))
  end

  test "a regression, fewer solved tasks, an unmeasured delta, or no run at all does not" do
    refute Quality.cleared?(
             :sampling,
             manifest([run(%{"cost_per_solved_task_delta_pct" => 1.2})])
           )

    refute Quality.cleared?(
             :sampling,
             manifest([run(%{"cost_per_solved_task_delta_pct" => nil})])
           )

    refute Quality.cleared?(:sampling, manifest([run(%{"families" => ["extractive_text"]})]))

    refute Quality.cleared?(
             :sampling,
             Path.join(System.tmp_dir!(), "absent-#{System.unique_integer()}.json")
           )
  end

  test "the newest run wins" do
    old = run(%{"ran_at" => "2026-08-01T00:00:00Z"})
    new = run(%{"ran_at" => "2026-08-22T00:00:00Z", "cost_per_solved_task_delta_pct" => 3.0})
    refute Quality.cleared?(:sampling, manifest([old, new]))

    assert Quality.cleared?(
             :sampling,
             manifest([new |> Map.put("ran_at", "2026-07-01T00:00:00Z"), old])
           )
  end
end
