defmodule Mix.Tasks.Ixway.Fleet.CalibrateTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Ixway.Fleet.Calibration
  alias Mix.Tasks.Ixway.Fleet.Calibrate

  setup do
    directory =
      Path.join(System.tmp_dir!(), "ixway-calibration-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    previous_shell = Mix.shell()
    Mix.shell(Mix.Shell.IO)

    on_exit(fn ->
      Mix.shell(previous_shell)
      File.rm_rf!(directory)
    end)

    %{directory: directory}
  end

  test "offline command prints an inert proposal and preserves incomplete coverage", %{
    directory: directory
  } do
    input = Path.join(directory, "measurements.json")
    File.write!(input, Jason.encode!(measurement()))
    output = capture_io(fn -> Calibrate.run(["--input", input]) end)
    proposal = Jason.decode!(output)
    assert proposal["activation"] == "proposal_only"
    assert proposal["profile"]["prefill_tps"] == 500.0
    assert "incomplete_strata" in proposal["warnings"]
    assert proposal["profile"]["calibration"]["identity"]["backend_id"] == "offline-gpu"
  end

  test "output export refuses to overwrite an existing proposal", %{directory: directory} do
    input = Path.join(directory, "measurements.json")
    output = Path.join(directory, "proposal.json")
    File.write!(input, Jason.encode!(measurement()))
    capture_io(fn -> Calibrate.run(["--input", input, "--out", output]) end)
    saved = File.read!(output)
    assert Jason.decode!(saved)["activation"] == "proposal_only"

    assert_raise Mix.Error, ~r/already exists/, fn ->
      Calibrate.run(["--input", input, "--out", output])
    end

    assert File.read!(output) == saved
  end

  test "CLI rejects oversized non-file input and invalid options before exporting", %{
    directory: directory
  } do
    oversized = Path.join(directory, "large.json")
    File.write!(oversized, String.duplicate("x", Calibration.max_bytes() + 1))
    assert_raise Mix.Error, ~r/byte limit/, fn -> Calibrate.run(["--input", oversized]) end
    assert_raise Mix.Error, ~r/regular file/, fn -> Calibrate.run(["--input", directory]) end
    assert_raise Mix.Error, ~r/--input is required/, fn -> Calibrate.run([]) end

    assert_raise Mix.Error, ~r/between 1 and 30/, fn ->
      Calibrate.run(["--input", oversized, "--max-age-days", "31"])
    end
  end

  defp measurement do
    backend = %{
      id: "offline-gpu",
      engine: :vllm,
      base_url: "http://gpu.test:8000/v1",
      resource_group: "card",
      replica_group: "approved",
      deployment_revision: "deploy-v1",
      max_parallel: 1,
      model_profiles: %{
        "model" => %{"revision" => "weights-v1", "quantization" => "Q4", "context_tokens" => 8192}
      }
    }

    %{
      "schema_version" => 1,
      "source_ref" => "offline-command-regression",
      "identity" => Calibration.identity(backend, "model"),
      "samples" => [
        %{
          "id" => "run-1",
          "observed_at" =>
            DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.to_iso8601(),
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
      ]
    }
  end
end
