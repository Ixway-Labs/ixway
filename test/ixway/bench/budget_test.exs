defmodule Ixway.Bench.BudgetTest do
  # Pure comparison over maps.
  use ExUnit.Case, async: true

  alias Ixway.Bench.Budget

  @report %{
    "ttft_ms" => %{"added_p50" => 0.143, "ratio_p50" => 2.23},
    "per_chunk_ms" => %{"added_p50" => 0.003},
    "concurrent_ttft_ms" => %{"ratio_p50" => 3.79},
    "sustained" => %{
      "schedule_slip_ms" => %{"missed_intervals" => 0},
      "failure_rate" => 0.0,
      "peak_rss_mb" => 191.8,
      "rss_growth_mb" => 4.8
    },
    "shaped" => %{
      "ttft_ms" => %{"added_p50" => 1.2, "ratio_p50" => 3.1},
      "per_chunk_ms" => %{"added_p50" => 0.004},
      "concurrent_ttft_ms" => %{"ratio_p50" => 2.9}
    },
    "routed" => %{
      "ttft_ms" => %{"added_p50" => 3.9, "ratio_p50" => 14.2, "routing_p50" => 2.2},
      "per_chunk_ms" => %{"added_p50" => 0.02},
      "concurrent_ttft_ms" => %{"ratio_p50" => 8.4}
    },
    "routed_external" => %{
      "ttft_ms" => %{
        "added_p50" => 7.1,
        "ratio_p50" => 26.4,
        "external_routing_p50" => 5.3
      },
      "per_chunk_ms" => %{"added_p50" => 0.035},
      "concurrent_ttft_ms" => %{"ratio_p50" => 15.9},
      "switchyard_hits" => 943
    },
    "classified" => %{
      "ttft_ms" => %{
        "added_p50" => 6.4,
        "ratio_p50" => 22.1,
        "classifier_routing_p50" => 4.4
      },
      "per_chunk_ms" => %{"added_p50" => 0.031},
      "concurrent_ttft_ms" => %{"ratio_p50" => 13.2},
      "judge_calls" => 941
    },
    "stored" => %{
      "ttft_ms" => %{"added_p50" => 0.41, "ratio_p50" => 3.6},
      "per_chunk_ms" => %{"added_p50" => 0.006},
      "concurrent_ttft_ms" => %{"ratio_p50" => 3.2},
      "recorded" => 320
    }
  }

  describe "check/2" do
    test "passes when every metric is under its ceiling, and reports the headroom" do
      ceilings = %{"ttft_added_p50_ms" => 0.6, "sustained_rss_growth_mb" => 40.0}

      assert {:ok, results} = Budget.check(@report, ceilings)
      assert Enum.all?(results, & &1.ok?)

      # Passing metrics are returned too: a check that only speaks up on
      # failure gives no signal about how close the drift has got.
      assert %{metric: "sustained_rss_growth_mb", measured: 4.8, ceiling: 40.0} =
               Enum.find(results, &(&1.metric == "sustained_rss_growth_mb"))
    end

    test "fails the whole check when one metric exceeds, and names only that one" do
      ceilings = %{"ttft_added_p50_ms" => 0.6, "sustained_rss_growth_mb" => 1.0}

      assert {:error, results} = Budget.check(@report, ceilings)

      assert Enum.filter(results, &(not &1.ok?)) |> Enum.map(& &1.metric) == [
               "sustained_rss_growth_mb"
             ]
    end

    test "an exactly-equal measurement passes — a ceiling is a ceiling, not a wall" do
      assert {:ok, _results} = Budget.check(@report, %{"sustained_failure_rate" => 0.0})
    end

    test "an unmeasurable metric FAILS rather than passing" do
      # The whole point: a ratchet that reads "no data" as "within budget" is
      # a ratchet that has silently stopped protecting anything, and it looks
      # exactly like a green run. The sustained lane can go missing for
      # mundane reasons — --skip-sustained, no `ps` on the box — which is
      # precisely when this must be loud.
      report = Map.put(@report, "sustained", nil)

      assert {:error, results} = Budget.check(report, %{"sustained_peak_rss_mb" => 400.0})
      assert [%{measured: nil, ok?: false}] = results
    end

    test "an unknown metric name raises instead of silently matching nothing" do
      assert_raise ArgumentError, ~r/unknown ratchet metric/, fn ->
        Budget.check(@report, %{"sustained_vibes" => 1.0})
      end
    end
  end

  describe "the committed budget file" do
    test "declares both profiles, and CI is never tighter than local" do
      assert {:ok, local} = Budget.ceilings("local")
      assert {:ok, ci} = Budget.ceilings("ci")

      assert Map.keys(local) == Map.keys(ci)

      for {metric, local_ceiling} <- local do
        assert ci[metric] >= local_ceiling,
               "#{metric}: the CI backstop (#{ci[metric]}) is tighter than the local " <>
                 "ratchet (#{local_ceiling}), which inverts what the two profiles are for"
      end
    end

    test "every declared ceiling names a metric the reports actually carry" do
      # A budget entry that matches nothing raises in `measure/2`; running
      # every committed key through it is what stops a renamed report field
      # from quietly retiring a gate.
      {:ok, ceilings} = Budget.ceilings("local")

      for metric <- Map.keys(ceilings) do
        assert Budget.measure(@report, metric) != :no_such_metric
      end
    end

    test "one missed arrival interval invalidates a successful run" do
      {:ok, local} = Budget.ceilings("local")
      report = put_in(@report, ["sustained", "schedule_slip_ms", "missed_intervals"], 1)

      assert {:error, [%{ok?: false}]} =
               Budget.check(report, Map.take(local, ["sustained_missed_intervals"]))
    end

    test "the sustained gates are present and armed" do
      {:ok, local} = Budget.ceilings("local")

      assert local["sustained_failure_rate"] == 0.0
      assert is_number(local["sustained_peak_rss_mb"])
      assert is_number(local["sustained_rss_growth_mb"])
    end

    test "the shaped gates are present and armed, and a skipped shaped lane fails them" do
      {:ok, local} = Budget.ceilings("local")

      for metric <-
            ~w(shaped_ttft_added_p50_ms shaped_per_chunk_added_p50_ms shaped_concurrent_ttft_ratio_p50) do
        assert is_number(local[metric]), "#{metric} is not armed in bench/budget.json"
        assert is_number(Budget.measure(@report, metric))
      end

      # The shaped lane is a new report section; a report written before it
      # existed, or by a run that lost it, must read as a failed gate and not
      # as "within budget" (the same rule the sustained lane established).
      assert {:error, results} =
               Budget.check(Map.delete(@report, "shaped"), %{"shaped_ttft_added_p50_ms" => 5.0})

      assert [%{measured: nil, ok?: false}] = results
    end

    test "the routed gates are present and armed, and a skipped routed lane fails them" do
      {:ok, local} = Budget.ceilings("local")

      for metric <- ~w(routed_ttft_added_p50_ms routed_concurrent_ttft_ratio_p50) do
        assert is_number(local[metric]), "#{metric} is not armed in bench/budget.json"
        assert is_number(Budget.measure(@report, metric))
      end

      # Same rule the sustained and shaped lanes established: a report
      # written before this lane existed, or by a run that lost it, reads as
      # a failed gate rather than as "within budget".
      assert {:error, results} =
               Budget.check(Map.delete(@report, "routed"), %{
                 "routed_ttft_added_p50_ms" => 6.0,
                 "routed_concurrent_ttft_ratio_p50" => 20.0
               })

      assert Enum.all?(results, &match?(%{measured: nil, ok?: false}, &1))
    end

    test "the routed concurrent gate reads the routed lane's own concurrent ratio" do
      # The whole risk in a second `routed_*` gate is that it reads the
      # passthrough or shaped lane's number and reports green about a lane it
      # never touched. Three distinct values in the fixture, one assertion
      # that picks out the routed one.
      assert Budget.measure(@report, "routed_concurrent_ttft_ratio_p50") == 8.4
      assert Budget.measure(@report, "shaped_concurrent_ttft_ratio_p50") == 2.9
      assert Budget.measure(@report, "concurrent_ttft_ratio_p50") == 3.79

      # And it is a ceiling like every other entry: over fails, under passes.
      assert {:error, [%{metric: "routed_concurrent_ttft_ratio_p50", measured: 8.4, ok?: false}]} =
               Budget.check(@report, %{"routed_concurrent_ttft_ratio_p50" => 8.0})

      assert {:ok, _results} =
               Budget.check(@report, %{"routed_concurrent_ttft_ratio_p50" => 20.0})
    end

    test "the routed_external gate is present and armed, and a skipped lane fails it" do
      {:ok, local} = Budget.ceilings("local")

      assert is_number(local["routed_external_ttft_added_p50_ms"]),
             "routed_external_ttft_added_p50_ms is not armed in bench/budget.json"

      assert is_number(Budget.measure(@report, "routed_external_ttft_added_p50_ms"))

      # The same rule the sustained, shaped and routed lanes established: a
      # report written before this lane existed, or by a run that lost it,
      # reads as a failed gate rather than as "within budget".
      assert {:error, [%{measured: nil, ok?: false}]} =
               Budget.check(Map.delete(@report, "routed_external"), %{
                 "routed_external_ttft_added_p50_ms" => 12.0
               })
    end

    test "the routed_external gate reads its own lane's number, not a neighbour's" do
      # Four lanes now report an `added_p50`, and this one measures a
      # synchronous HTTP hop the other three never make. A gate that read the
      # routed or shaped lane's field would report green about a lane it
      # never touched, which is the whole failure mode the hit count and this
      # assertion exist against.
      assert Budget.measure(@report, "routed_external_ttft_added_p50_ms") == 7.1
      assert Budget.measure(@report, "routed_ttft_added_p50_ms") == 3.9
      assert Budget.measure(@report, "shaped_ttft_added_p50_ms") == 1.2
      assert Budget.measure(@report, "ttft_added_p50_ms") == 0.143

      # And it is a ceiling like every other entry: over fails, under passes.
      assert {:error, [%{metric: "routed_external_ttft_added_p50_ms", ok?: false}]} =
               Budget.check(@report, %{"routed_external_ttft_added_p50_ms" => 7.0})

      assert {:ok, _results} =
               Budget.check(@report, %{"routed_external_ttft_added_p50_ms" => 12.0})
    end

    test "the classified gate is present and armed, and a skipped lane fails it" do
      {:ok, local} = Budget.ceilings("local")

      assert is_number(local["classified_ttft_added_p50_ms"]),
             "classified_ttft_added_p50_ms is not armed in bench/budget.json"

      assert is_number(Budget.measure(@report, "classified_ttft_added_p50_ms"))

      # The same rule the sustained, shaped, routed and routed_external lanes
      # established: a report written before this lane existed, or by a run
      # that lost it, reads as a failed gate rather than as "within budget".
      assert {:error, [%{measured: nil, ok?: false}]} =
               Budget.check(Map.delete(@report, "classified"), %{
                 "classified_ttft_added_p50_ms" => 12.0
               })
    end

    test "the classified gate reads its own lane's number, not a neighbour's" do
      # Five lanes report an `added_p50` now, and this one measures a judge
      # call the other four never make. A gate reading the routed_external
      # lane's field would report green about a lane it never touched — the
      # failure mode the judge-call count and this assertion exist against.
      assert Budget.measure(@report, "classified_ttft_added_p50_ms") == 6.4
      assert Budget.measure(@report, "routed_external_ttft_added_p50_ms") == 7.1
      assert Budget.measure(@report, "routed_ttft_added_p50_ms") == 3.9
      assert Budget.measure(@report, "shaped_ttft_added_p50_ms") == 1.2
      assert Budget.measure(@report, "ttft_added_p50_ms") == 0.143

      # And it is a ceiling like every other entry: over fails, under passes.
      assert {:error, [%{metric: "classified_ttft_added_p50_ms", ok?: false}]} =
               Budget.check(@report, %{"classified_ttft_added_p50_ms" => 6.0})

      assert {:ok, _results} =
               Budget.check(@report, %{"classified_ttft_added_p50_ms" => 12.0})
    end

    test "the classified lane's concurrent ratio is recorded but deliberately not gated" do
      # ADR-0089 decision 5 asks for a ceiling and a watched red run, and the
      # seed that produces the red run is a per-request sleep in the judge —
      # which serializes nothing, so a concurrent ceiling drawn from these
      # runs would be one the seed does not cross. That is not a gate. The
      # number is computed, printed and written to overhead.json all the
      # same, exactly as `routed_external`'s is, and this test pins the
      # decision so a later reader finds it deliberate rather than forgotten.
      {:ok, local} = Budget.ceilings("local")

      refute Map.has_key?(local, "classified_concurrent_ttft_ratio_p50")
      refute Map.has_key?(local, "routed_external_concurrent_ttft_ratio_p50")

      assert @report["classified"]["concurrent_ttft_ms"]["ratio_p50"] == 13.2
    end

    test "the stored lane is held to the passthrough ceilings, and a skipped lane fails them" do
      for profile <- ["local", "ci"], {:ok, ceilings} = Budget.ceilings(profile) do
        assert ceilings["stored_ttft_added_p50_ms"] == ceilings["ttft_added_p50_ms"]
        assert ceilings["stored_per_chunk_added_p50_ms"] == ceilings["per_chunk_added_p50_ms"]

        assert ceilings["stored_concurrent_ttft_ratio_p50"] ==
                 ceilings["concurrent_ttft_ratio_p50"]
      end

      assert Budget.measure(@report, "stored_ttft_added_p50_ms") == 0.41
      assert Budget.measure(@report, "stored_per_chunk_added_p50_ms") == 0.006
      assert Budget.measure(@report, "stored_concurrent_ttft_ratio_p50") == 3.2

      assert {:error, [%{measured: nil, ok?: false}]} =
               Budget.check(Map.delete(@report, "stored"), %{"stored_ttft_added_p50_ms" => 0.6})
    end

    test "an unknown profile is an error, not an empty ceiling set" do
      assert {:error, message} = Budget.ceilings("staging")
      assert message =~ "no staging_ceilings"
    end
  end
end
