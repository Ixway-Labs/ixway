defmodule Ixway.Batches.SchedulerTest do
  use ExUnit.Case, async: true
  alias Ixway.Batches.Scheduler
  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.Routing.Economic
  alias Ixway.Routing.Compiler

  test "chooses a cheaper future window and records replay evidence" do
    plans = [plan(0, 100, 10), plan(100, 500, 1)]
    chosen = Scheduler.choose(plans, 100, 100, 0, 500, [], %{"cloud" => 1})
    assert chosen["start"] == 100
    assert chosen["finish"] <= 495
    assert chosen["reason"] == "future_window"
    assert chosen["generation"] == elem(Enum.at(plans, 1), 1)["generation"]
    assert chosen == Scheduler.choose(plans, 100, 100, 0, 500, [], %{"cloud" => 1})
  end

  test "deadline, window length and latency cost can reject a later discount" do
    plans = [plan(0, 100, 10), plan(100, 500, 1)]
    assert Scheduler.choose(plans, 100, 100, 0, 102, [], %{})["start"] == 0
    weighted = [plan(0, 100, 10, 1), plan(100, 500, 1, 1)]
    assert Scheduler.choose(weighted, 100, 100, 0, 500, [], %{})["start"] == 0

    assert Scheduler.choose([plan(0, 1, 1)], 100, 100, 0, 500, [], %{})["reason"] ==
             "no_feasible_window"
  end

  test "background reservations spread work and tie-break toward earlier execution" do
    plans = [plan(0, 100, 10), plan(100, 500, 1)]
    reservation = %{"start" => 100, "finish" => 120, "backends" => ["cloud"]}

    assert Scheduler.choose(plans, 100, 100, 0, 500, [reservation], %{"cloud" => 1})["start"] ==
             120

    assert Scheduler.choose(plans, 100, 100, 0, 500, [reservation], %{"cloud" => 2})["start"] ==
             100

    equal = [plan(0, 100, 1), plan(100, 500, 1)]
    assert Scheduler.choose(equal, 100, 100, 0, 500, [], %{})["start"] == 0
  end

  test "unknown prices and unbounded sizes execute immediately without a fabricated forecast" do
    assert Scheduler.choose([{:error, :incomplete_facts}], 1, 1, 10, 500, [], %{}) ==
             %{"start" => 10, "reason" => "incomplete_horizon"}

    assert Scheduler.choose([plan(0, 500, 1)], 2_000_000, 1, 10, 500, [], %{})["reason"] ==
             "no_feasible_window"
  end

  test "two endpoint aliases on one resource group share future capacity" do
    {:ok, raw} = plan(0, 500, 1)
    facts = Enum.map(raw["facts"], &Map.put(&1, "capacity_key", "resource:shared-gpu"))

    reservation = %{
      "start" => 0,
      "finish" => 30,
      "backends" => ["other-endpoint"],
      "capacity_keys" => ["resource:shared-gpu"]
    }

    chosen =
      Scheduler.choose([{:ok, %{raw | "facts" => facts}}], 100, 100, 0, 500, [reservation], %{
        "resource:shared-gpu" => 1
      })

    assert chosen["start"] == 30
    assert chosen["capacity_keys"] == ["resource:shared-gpu"]
    assert chosen["backends"] == ["cloud"]
  end

  test "legacy empty facts retain backend reservation conflicts" do
    {:ok, raw} = plan(0, 500, 1)
    legacy = %{raw | "facts" => []}
    reservation = %{"start" => 0, "finish" => 30, "backends" => ["cloud"]}

    chosen = Scheduler.choose([{:ok, legacy}], 100, 100, 0, 500, [reservation], %{"cloud" => 1})

    assert chosen["start"] == 30
    assert chosen["capacity_keys"] == ["cloud"]
    assert chosen["signature"] == raw["signature"]
  end

  test "a saved reservation retains its old resource and also occupies its current resource" do
    {:ok, raw} = plan(0, 500, 1)
    facts = Enum.map(raw["facts"], &Map.put(&1, "capacity_key", "resource:new-gpu"))

    reservation = %{
      "start" => 0,
      "finish" => 30,
      "backends" => ["moved-endpoint"],
      "capacity_keys" => ["resource:old-gpu"]
    }

    capacities = %{
      "resource:new-gpu" => 1,
      "resource:old-gpu" => 1,
      "__resource_keys__" => %{"moved-endpoint" => "resource:new-gpu"}
    }

    for key <- ["resource:new-gpu", "resource:old-gpu"] do
      facts = Enum.map(facts, &Map.put(&1, "capacity_key", key))

      chosen =
        Scheduler.choose(
          [{:ok, %{raw | "facts" => facts}}],
          100,
          100,
          0,
          500,
          [reservation],
          capacities
        )

      assert chosen["start"] == 30
    end
  end

  test "empty and partial legacy facts use current shared resources while explicit facts stay authoritative" do
    {:ok, raw} = plan(0, 500, 1)

    bucket =
      Enum.find(
        raw["buckets"],
        &(&1["priority"] == "batch" and &1["input"] >= 100 and &1["output"] >= 100)
      )

    [score] = bucket["scores"]
    peer_score = put_in(score, ["target", "backend"], "cloud-peer")
    bucket = %{bucket | "scores" => [score, peer_score]}
    explicit_fact = Map.put(hd(raw["facts"]), "capacity_key", "resource:explicit")
    reservation = %{"start" => 0, "finish" => 30, "backends" => ["running-peer"]}

    capacities = %{
      "resource:current" => 1,
      "resource:explicit" => 1,
      "resource:shared" => 1,
      "__resource_keys__" => %{
        "cloud" => "resource:current",
        "cloud-peer" => "resource:shared",
        "running-peer" => "resource:shared"
      }
    }

    for {facts, expected_keys} <- [
          {[], ["resource:current", "resource:shared"]},
          {[explicit_fact], ["resource:explicit", "resource:shared"]}
        ] do
      legacy = %{raw | "facts" => facts, "buckets" => [bucket]}
      chosen = Scheduler.choose([{:ok, legacy}], 100, 100, 0, 500, [reservation], capacities)

      assert chosen["start"] == 30
      assert chosen["capacity_keys"] == expected_keys
      assert chosen["backends"] == ["cloud", "cloud-peer"]
      assert chosen["signature"] == raw["signature"]
    end
  end

  defp plan(left, right, rate, weight \\ 0) do
    target = %{backend: "cloud", model: "model"}

    intent = %Intent{
      name: "ixway/test",
      capability: :standard,
      targets: [target],
      strategy: {Economic, [latency_usd_per_second: weight]}
    }

    Compiler.compile(
      intent,
      [
        %{
          "target" => %{"backend" => "cloud", "model" => "model"},
          "ttft_ms" => 100,
          "output_tps" => 100,
          "queue_wait_ms" => 0,
          "input_per_mtok" => rate,
          "output_per_mtok" => rate
        }
      ],
      left,
      right
    )
  end
end
