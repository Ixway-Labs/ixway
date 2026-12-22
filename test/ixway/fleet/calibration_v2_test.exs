defmodule Ixway.Fleet.CalibrationV2Test do
  use ExUnit.Case, async: true
  alias Ixway.Fleet.{Calibration, CalibrationV2}

  @now ~U[2026-10-28 12:00:00Z]
  defp backend do
    %{
      id: "serial-fixture",
      engine: :ollama,
      base_url: "http://engine.test:11434/v1",
      resource_group: "serial-card",
      replica_group: "identical-fixtures",
      deployment_revision: "fixture-v1",
      max_parallel: 1,
      telemetry: %{"workload_scope" => "gateway_only"},
      model_profiles: %{
        "tiny" => %{
          "revision" => "sha256-fixture",
          "quantization" => "Q4",
          "context_tokens" => 4096
        }
      }
    }
  end

  defp sample(id) do
    %{
      "id" => id,
      "observed_at" => DateTime.to_iso8601(DateTime.add(@now, -60, :second)),
      "input_tokens" => 1024,
      "output_tokens" => 128,
      "prefill_ms" => 2048,
      "decode_ms" => 6400,
      "concurrency" => 1,
      "state" => "warm",
      "cache_state" => "uncached",
      "token_source" => "engine",
      "timing_source" => "engine"
    }
  end

  defp proposal(count \\ 3) do
    doc =
      CalibrationV2.template(backend(), "tiny")
      |> Map.put("samples", Enum.map(1..count, &sample("train-#{&1}")))

    assert {:ok, proposal} = Calibration.propose(Jason.encode!(doc), now: @now)
    proposal
  end

  test "serial warm hardware can establish its measured subset without fabricating missing strata" do
    proposal = proposal()
    profile = proposal["profile"]
    evidence = profile["calibration"]
    assert Calibration.validate_evidence!(evidence) == evidence
    assert evidence["strata"]["short:short:serial:warm"]["count"] == 3
    assert evidence["coverage"]["short:short:concurrent:cold"] == 0
    assert "cold_load_unmeasured" in evidence["warnings"]
    assert CalibrationV2.domain_state(evidence, sample("probe")) == :supported

    assert CalibrationV2.domain_state(evidence, Map.put(sample("probe"), "concurrency", 2)) ==
             :outside

    assert CalibrationV2.domain_state(evidence, Map.put(sample("probe"), "state", "cold")) ==
             :outside

    assert CalibrationV2.domain_state(evidence, Map.delete(sample("probe"), "output_tokens")) ==
             :unknown

    installed = put_in(backend(), [:model_profiles, "tiny"], profile)
    assert Calibration.status(profile, installed, "tiny", now: @now).state == :current
    refute Map.has_key?(profile, "load_ms")
    refute Map.has_key?(profile, "class")
  end

  test "too few samples or missing strata never turn unknown coverage into zero work" do
    evidence = proposal(1)["profile"]["calibration"]
    assert CalibrationV2.domain_state(evidence, sample("probe")) == :insufficient
    empty = put_in(evidence, ["strata"], %{})
    assert CalibrationV2.domain_state(empty, sample("probe")) == :insufficient
  end

  test "held-out diagnostics reject training overlap and non-engine timing" do
    profile = proposal()["profile"]
    assert {:error, :training_overlap} = CalibrationV2.diagnostics(profile, [sample("train-1")])

    assert {:ok, report} =
             CalibrationV2.diagnostics(
               profile,
               [sample("held-out-1"), Map.put(sample("outside"), "concurrency", 2)]
             )

    assert report.offered == 2
    assert report.covered == 1
    assert report.excluded == 1
    assert [row] = report.residuals
    assert row.prefill_error_ms == 0.0
    assert row.decode_error_ms == 0.0

    assert {:error, :invalid_holdout} =
             CalibrationV2.diagnostics(
               profile,
               [Map.put(sample("client-ttft"), "timing_source", "client")]
             )
  end

  test "full serving dependency changes invalidate imported evidence" do
    profile = proposal()["profile"]
    installed = put_in(backend(), [:model_profiles, "tiny"], profile)
    changed = Map.put(installed, :base_url, "http://different.test:11434/v1")
    assert Calibration.status(profile, changed, "tiny", now: @now).state == :drifted
    doc = CalibrationV2.template(backend(), "tiny") |> Map.put("samples", [sample("one")])

    assert {:error, _} =
             Calibration.propose(put_in(doc, ["envelope", "input_tokens"], [1, 4096]), now: @now)
  end
end
