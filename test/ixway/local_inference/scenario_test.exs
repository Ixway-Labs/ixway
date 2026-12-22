defmodule Ixway.LocalInference.ScenarioTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO
  alias Ixway.Fleet.{Calibration, CalibrationV2}
  alias Ixway.LocalInference.Scenario
  alias Mix.Tasks.Ixway.Local.Plan

  defp profile do
    now = DateTime.utc_now()

    backend = %{
      id: "scenario-fixture",
      engine: :ollama,
      resource_group: "fixture-card",
      replica_group: "fixture",
      deployment_revision: "fixture",
      max_parallel: 1,
      telemetry: %{"workload_scope" => "gateway_only"},
      base_url: "http://fixture.invalid",
      model_profiles: %{
        "tiny" => %{"revision" => "fixture", "quantization" => "Q4", "context_tokens" => 4096}
      }
    }

    samples =
      for n <- 1..3 do
        %{
          "id" => "training-#{n}",
          "observed_at" => DateTime.to_iso8601(DateTime.add(now, -60)),
          "input_tokens" => 1000,
          "output_tokens" => 100,
          "prefill_ms" => 1000,
          "decode_ms" => 1000,
          "concurrency" => 1,
          "state" => "warm",
          "cache_state" => "uncached",
          "token_source" => "engine",
          "timing_source" => "engine"
        }
      end

    doc = CalibrationV2.template(backend, "tiny") |> Map.put("samples", samples)
    {:ok, proposal} = Calibration.propose(Jason.encode!(doc), now: now)
    proposal["profile"]
  end

  defp subject,
    do: %{
      "model" => "tiny",
      "request_digests" => ["frozen-case"],
      "max_output_tokens" => 256,
      "template_reserve_tokens" => 512,
      "context_tokens" => 4096
    }

  defp arrival(id, session),
    do: %{
      "id" => id,
      "session" => session,
      "arrival_ms" => 0,
      "deadline_ms" => 3000,
      "input_tokens" => 1000,
      "output_tokens" => 100,
      "state" => "warm",
      "portable" => true,
      "request_digest" => "frozen-case",
      "final" => true
    }

  defp options(replicas),
    do: %{
      "replicas" => replicas,
      "initial_idle" => true,
      "direct_clients" => false,
      "uncertain_work" => false
    }

  @tag :tmp_dir
  test "offline planning keeps the offered load, limits and qualification caveat in a private file",
       %{tmp_dir: dir} do
    input = Path.join(dir, "packet.json")
    output = Path.join(dir, "report.json")
    args = ["--packet", input, "--output", output]

    packet = %{
      profile: profile(),
      subject: subject(),
      arrivals: [arrival("one", "s1")],
      scenarios: [options(1), Map.put(options(1), "context_tokens", 512)]
    }

    File.write!(input, Jason.encode!(packet))
    assert capture_io(fn -> Plan.run(args) end) =~ "1 offered arrivals across 2"
    bytes = File.read!(output)
    assert Bitwise.band(File.stat!(output).mode, 0o777) == 0o600
    report = Jason.decode!(bytes)
    assert report["qualification"] =~ "Offline supplied packet"
    assert report["hardware_charging"] == "unpriced"
    assert [ordinary, constrained] = report["scenarios"]
    assert ordinary["forecast_completed"] == 1
    assert constrained["forecast_completed"] == 0
    assert constrained["slo_denominator"] == 1
    assert_raise File.Error, fn -> Plan.run(args) end
    assert File.read!(output) == bytes
  end

  @tag :tmp_dir
  test "offline planning refuses an invalid packet before writing anything", %{tmp_dir: dir} do
    input = Path.join(dir, "packet.json")
    output = Path.join(dir, "report.json")
    args = ["--packet", input, "--output", output]
    assert_raise Mix.Error, ~r/Supply/, fn -> Plan.run([]) end
    File.write!(input, String.duplicate("x", 2_097_153))
    assert_raise Mix.Error, ~r/exceeds/, fn -> Plan.run(args) end
    File.write!(input, Jason.encode!(%{profile: profile()}))
    assert_raise Mix.Error, ~r/Scenario refused/, fn -> Plan.run(args) end
    refute File.exists?(output)

    for {arrivals, variants} <- [{nil, []}, {[nil], [options(1)]}, {[arrival("one", "s")], [nil]}] do
      assert {:error, :invalid_scenario_packet} =
               Scenario.replay(profile(), subject(), arrivals, variants)
    end
  end

  test "a burst retains every offered request and an extra independent device is an explicit assumption" do
    assert {:ok, report} =
             Scenario.replay(profile(), subject(), [arrival("one", "s1"), arrival("two", "s2")], [
               options(1),
               options(2)
             ])

    [serial, added] = report.scenarios
    assert serial.offered == 2 and serial.slo_denominator == 2
    assert serial.slo_met == 1
    assert added.slo_met == 2
    assert serial.cash_saving_usd == nil and report.hardware_charging == :unpriced
    assert report.quality == :not_resimulated
  end

  test "session children cannot use a second device before their actual modeled parent finishes" do
    rows = [arrival("one", "session"), Map.put(arrival("two", "session"), "parent_id", "one")]

    assert {:ok, %{scenarios: [scenario]}} =
             Scenario.replay(profile(), subject(), rows, [options(2)])

    [first, second] = scenario.rows
    assert second.start_ms == first.finish_ms
    assert scenario.slo_met == 1
  end

  test "outage, competition, missing initial work and unqualified state remain in the denominator" do
    inputs = [arrival("one", "s1"), Map.put(arrival("two", "s2"), "portable", false)]

    variants = [
      options(0),
      Map.put(options(1), "direct_clients", true),
      Map.put(options(1), "initial_idle", false),
      options(1)
    ]

    assert {:ok, %{scenarios: scenarios}} =
             Scenario.replay(profile(), subject(), inputs, variants)

    assert Enum.all?(scenarios, &(&1.offered == 2 and &1.slo_denominator == 2))
    assert Enum.map(scenarios, & &1.forecast_completed) == [0, 0, 0, 1]
    assert List.last(scenarios).excluded[:state_owner_not_replayed] == 1
  end

  test "unknown models, cold load and context/stratum changes do not become successful forecasts" do
    rows = [
      arrival("one", "s1") |> Map.put("state", "cold"),
      arrival("two", "s2") |> Map.put("input_tokens", 5000)
    ]

    assert {:ok, %{scenarios: [scenario]}} =
             Scenario.replay(profile(), subject(), rows, [options(1)])

    assert scenario.forecast_completed == 0
    assert scenario.slo_denominator == 2

    assert {:ok, %{scenarios: [changed]}} =
             Scenario.replay(profile(), subject(), [arrival("one", "s1")], [
               Map.put(options(1), "model", "unqualified")
             ])

    assert changed.excluded[:model_not_qualified] == 1
  end
end
