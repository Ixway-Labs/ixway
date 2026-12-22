defmodule Mix.Tasks.BenchmarkCommandsTest do
  # The loopback rig swaps node-wide gateway settings and telemetry handlers.
  use Ixway.DataCase, async: false

  import ExUnit.CaptureIO

  alias Ixway.Bench.{Budget, Rig, StubProvider}
  alias Ixway.Gateway.Routing.PlanCache
  alias Ixway.Operator.SettingsCache
  alias Ixway.ShapingSettings
  alias Mix.Tasks.Bench.{Capacity, Overhead, RoutingPlan}

  @tag :tmp_dir
  test "overhead writes all paired measurements but fails the ratchet for a skipped lane", %{
    tmp_dir: dir
  } do
    %{fixture: fixture} = Rig.shaped_body!()
    copy_into(dir, fixture)
    copy_into(dir, Budget.path())
    previous = Application.fetch_env(:ixway, Ixway.Gateway)
    deadline = Ixway.Shape.deadline_ms()

    output = File.cd!(dir, fn -> ShapingSettings.with_fold_deadline(&capture_overhead/0) end)

    assert output =~ "sustained lane skipped"
    assert output =~ "FAIL"
    assert Application.fetch_env(:ixway, Ixway.Gateway) == previous
    assert Ixway.Shape.deadline_ms() == deadline
    report = read_report(dir, "overhead")

    assert %{"iterations" => 2, "concurrency" => 1, "chunks_per_stream" => chunks} =
             report["meta"]

    assert chunks == length(StubProvider.bench_stream_chunks())
    assert Map.fetch!(report, "sustained") == nil

    assert %{
             "outcome" => "shaped",
             "families" => ["extractive_text"],
             "candidates" => 6,
             "folded_blocks" => 5,
             "bytes_before" => before_bytes,
             "bytes_after" => after_bytes
           } = report["shaped"]["fold"]

    assert is_integer(before_bytes) and is_integer(after_bytes)
    assert 0 < after_bytes and after_bytes < before_bytes
    assert report["routed"]["decision"]["strategy"] == "stage"
    assert report["routed_external"]["decision"]["verdict"] == "inline_hit"
    assert report["routed_external"]["switchyard_hits"] > 0
    assert report["classified"]["decision"]["strategy"] == "classifier"
    assert report["classified"]["judge_calls"] > 0

    for {lane, treatment} <- [
          {report, "proxied"}
          | for(key <- ~w(shaped routed routed_external classified), do: {report[key], key})
        ] do
      for metric <- ~w(ttft_ms concurrent_ttft_ms) do
        assert is_number(lane[metric]["direct"]["p50"])
        assert is_number(lane[metric][treatment]["p99"])
      end

      assert is_number(lane["per_chunk_ms"]["added_p50"])
    end
  end

  @tag :tmp_dir
  test "a single capacity step records offered load and successful replies", %{tmp_dir: dir} do
    assert_raise Mix.Error, ~r/comma-separated/, fn -> Capacity.run(~w(--steps 1,no)) end

    output =
      File.cd!(dir, fn ->
        capture_io(fn -> Capacity.run(~w(--steps 2 --duration 1 --cooldown 0)) end)
      end)

    assert output =~ "ran all 1 planned steps"

    assert [%{"offered_rps" => 2, "success_rate" => 1.0, "failures" => failures}] =
             read_report(dir, "capacity")

    assert failures == %{}
  end

  test "a seeded routing regression fails the ceiling and releases the temporary plan" do
    assert_raise Mix.Error, ~r/windows/, fn -> RoutingPlan.run(~w(--windows 601)) end

    assert_raise Mix.Error, ~r/unknown regression/, fn ->
      RoutingPlan.run(~w(--regression typo))
    end

    before = :ets.lookup(SettingsCache.table(), "routing.dispatch")

    output =
      capture_io(fn ->
        assert_raise Mix.Error, ~r/compiled routing component regression/, fn ->
          RoutingPlan.run(~w(--regression stall --windows 2))
        end
      end)

    assert output =~ "selected=cheap"
    assert output =~ "windows=2"
    assert :error = PlanCache.get("ixway/economic-bench", System.system_time(:second))
    assert :ets.lookup(SettingsCache.table(), "routing.dispatch") == before
  end

  defp capture_overhead do
    capture_io(fn ->
      assert_raise Mix.Error, ~r/sustained_failure_rate nil/, fn ->
        Overhead.run(~w(--iterations 2 --concurrency 1 --skip-sustained --check))
      end
    end)
  end

  defp copy_into(dir, path) do
    destination = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(destination))
    File.cp!(path, destination)
  end

  defp read_report(dir, name) do
    dir |> Path.join("bench/#{name}.json") |> File.read!() |> Jason.decode!()
  end
end
