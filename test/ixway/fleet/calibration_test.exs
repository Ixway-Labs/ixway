defmodule Ixway.Fleet.CalibrationTest do
  use ExUnit.Case, async: true

  alias Ixway.Fleet.Calibration

  @now ~U[2026-10-01 18:00:00Z]

  defp backend(overrides \\ %{}) do
    %{
      id: "gpu-a",
      engine: :vllm,
      base_url: "http://gpu-a.test:8000/v1",
      resource_group: "card-a",
      replica_group: "reviewed-replicas",
      deployment_revision: "serving-v1",
      max_parallel: 2,
      telemetry: %{"workload_scope" => "shared"},
      model_profiles: %{
        "model" => %{
          "revision" => "sha256-weights",
          "quantization" => "Q4",
          "context_tokens" => 8192
        }
      }
    }
    |> Map.merge(overrides)
  end

  defp sample(overrides \\ %{}) do
    %{
      "id" => "run-1",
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
    |> Map.merge(overrides)
  end

  defp document(samples \\ [sample()]) do
    %{
      "schema_version" => 1,
      "source_ref" => "operator-run-2026-10-01",
      "identity" => Calibration.identity(backend(), "model"),
      "samples" => samples
    }
  end

  defp installed(proposal) do
    profile = proposal["profile"]
    {profile, backend(%{model_profiles: %{"model" => profile}})}
  end

  test "measurement templates bind identity but cannot silently generate a usable profile" do
    template = Calibration.template(backend(), "model")
    assert template["identity"]["resource_group"] == "card-a"
    assert template["identity"]["artifact_revision"] == "sha256-weights"
    assert template["identity"]["max_parallel"] == 2
    assert template["samples"] == []
    assert {:error, message} = Calibration.propose(template, now: @now)
    assert message =~ "samples must contain"
  end

  test "measured phase timings propose rates and disclose sparse warm-only coverage" do
    assert {:ok, proposal} = Calibration.propose(document(), now: @now)
    assert proposal["activation"] == "proposal_only"
    profile = proposal["profile"]
    assert profile["prefill_tps"] == 500.0
    assert profile["decode_tps"] == 20.0
    refute Map.has_key?(profile, "load_ms")
    refute Map.has_key?(profile, "class")
    evidence = profile["calibration"]
    assert evidence["sample_count"] == 1
    assert evidence["coverage"]["short:short:serial:warm"] == 1
    assert evidence["warnings"] == ["incomplete_strata", "small_sample", "cold_load_unmeasured"]
    assert evidence["token_basis"] == "measured"
    assert Calibration.validate_evidence!(evidence) == evidence
    {profile, current} = installed(proposal)

    assert %{state: :current, warnings: [_, _, _]} =
             Calibration.status(profile, current, "model", now: @now)
  end

  test "slow represented strata bound the proposal even when fast samples are more numerous" do
    fast = for id <- 1..20, do: sample(%{"id" => "fast-#{id}"})

    slow =
      sample(%{
        "id" => "concurrent-slow",
        "concurrency" => 2,
        "prefill_ms" => 10_240,
        "decode_ms" => 25_600
      })

    assert {:ok, proposal} = Calibration.propose(document(fast ++ [slow]), now: @now)
    assert proposal["profile"]["prefill_tps"] == 100.0
    assert proposal["profile"]["decode_tps"] == 5.0
    assert proposal["profile"]["calibration"]["coverage"]["short:short:concurrent:warm"] == 1
  end

  test "sample digest identifies the corpus across JSON and ordering without retaining samples" do
    samples = [sample(), sample(%{"id" => "run-2", "decode_ms" => 12_800})]
    assert {:ok, first} = Calibration.propose(document(samples), now: @now)

    assert {:ok, reordered} =
             Calibration.propose(document(Enum.reverse(samples)) |> Jason.encode!(), now: @now)

    digest = first["profile"]["calibration"]["sample_fingerprint"]
    assert digest == reordered["profile"]["calibration"]["sample_fingerprint"]
    refute Map.has_key?(first["profile"]["calibration"], "samples")
    edited = List.update_at(samples, 1, &Map.put(&1, "decode_ms", 10_000))
    assert {:ok, changed} = Calibration.propose(document(edited), now: @now)
    refute digest == changed["profile"]["calibration"]["sample_fingerprint"]
  end

  test "cold load uses measured upper percentile while engine phases exclude load" do
    samples =
      for id <- 1..10 do
        sample(%{"id" => "cold-#{id}", "state" => "cold", "load_ms" => id * 100})
      end

    assert {:ok, proposal} = Calibration.propose(document(samples), now: @now)
    assert proposal["profile"]["load_ms"] == 900
    assert proposal["profile"]["prefill_tps"] == 500.0

    assert {:error, message} =
             Calibration.propose(document([sample(%{"state" => "cold"})]), now: @now)

    assert message =~ "load_ms"
  end

  test "coverage qualifies only after every representative stratum has repeated measurements" do
    samples =
      for input <- [1024, 4096],
          output <- [128, 512],
          concurrency <- [1, 2],
          state <- ["cold", "warm"],
          repeat <- 1..4 do
        sample(%{
          "id" => "#{input}-#{output}-#{concurrency}-#{state}-#{repeat}",
          "input_tokens" => input,
          "output_tokens" => output,
          "prefill_ms" => input * 2,
          "decode_ms" => output * 50,
          "concurrency" => concurrency,
          "state" => state,
          "load_ms" => 3000
        })
      end

    assert {:ok, proposal} = Calibration.propose(document(samples), now: @now)
    assert proposal["warnings"] == []
    evidence = proposal["profile"]["calibration"]
    assert evidence["sample_count"] == 64
    assert Enum.all?(Map.values(evidence["coverage"]), &(&1 == 4))
    assert Calibration.validate_evidence!(evidence) == evidence
  end

  test "estimated tokens cached prompts and client TTFT cannot become engine measurements" do
    for invalid <- [
          %{"token_source" => "estimate"},
          %{"timing_source" => "client_ttft"},
          %{"cache_state" => "hit"},
          %{"prefill_ms" => 0},
          %{"decode_ms" => -1},
          %{"output_tokens" => 0},
          %{"input_tokens" => 8192},
          %{"concurrency" => "2"},
          %{"observed_at" => "2026-10-01T19:00:00Z"},
          %{"observed_at" => "2026-10-01T11:00:00-07:00"},
          %{"prompt" => "must never be imported"}
        ] do
      assert {:error, _message} = Calibration.propose(document([sample(invalid)]), now: @now)
    end
  end

  test "duplicate sample ids and incomplete deployment identities are rejected" do
    assert {:error, message} = Calibration.propose(document([sample(), sample()]), now: @now)
    assert message =~ "unique"

    for field <-
          ~w(resource_group replica_group deployment_revision artifact_revision quantization context_tokens) do
      invalid = put_in(document(), ["identity", field], nil)
      assert {:error, _message} = Calibration.propose(invalid, now: @now)
    end

    for url <- ["http://secret:password@host/v1", "http://host/v1?key=secret", "http://host/#key"] do
      invalid = put_in(document(), ["identity", "base_url"], url)
      assert {:error, message} = Calibration.propose(invalid, now: @now)
      refute message =~ "password"
    end
  end

  test "freshness starts at the oldest included observation and expiry is inclusive" do
    old = sample(%{"id" => "old", "observed_at" => "2026-09-20T18:00:00Z"})
    assert {:ok, proposal} = Calibration.propose(document([old, sample()]), now: @now)
    evidence = proposal["profile"]["calibration"]
    assert evidence["first_observed_at"] == "2026-09-20T18:00:00Z"
    assert evidence["expires_at"] == "2026-09-27T18:00:00Z"
    {profile, current} = installed(proposal)
    assert %{state: :stale} = Calibration.status(profile, current, "model", now: @now)

    assert {:ok, fresh} = Calibration.propose(document(), now: @now, max_age_seconds: 3600)
    {profile, current} = installed(fresh)
    assert %{state: :current} = Calibration.status(profile, current, "model", now: @now)
    expired = DateTime.add(@now, 3540, :second)
    assert %{state: :stale} = Calibration.status(profile, current, "model", now: expired)
  end

  test "deployment endpoint hardware and profile edits invalidate imported evidence" do
    assert {:ok, proposal} = Calibration.propose(document(), now: @now)
    {profile, current} = installed(proposal)

    for override <- [
          %{id: "other"},
          %{base_url: "http://moved.test:8000/v1"},
          %{engine: :sglang},
          %{resource_group: "card-b"},
          %{replica_group: "other-pool"},
          %{deployment_revision: "serving-v2"},
          %{max_parallel: 4},
          %{telemetry: %{"workload_scope" => "gateway_only"}}
        ] do
      assert %{state: :drifted, reason: :deployment_changed} =
               Calibration.status(profile, Map.merge(current, override), "model", now: @now)
    end

    for field <- ~w(revision quantization context_tokens) do
      edited = Map.put(profile, field, "changed")
      updated = Map.put(current, :model_profiles, %{"model" => edited})

      assert %{state: :drifted, reason: :deployment_changed} =
               Calibration.status(edited, updated, "model", now: @now)
    end

    for field <- ~w(prefill_tps decode_tps load_ms source_ref) do
      edited = Map.put(profile, field, if(field == "source_ref", do: "another-run", else: 900))
      updated = Map.put(current, :model_profiles, %{"model" => edited})

      assert %{state: :drifted, reason: :profile_changed} =
               Calibration.status(edited, updated, "model", now: @now)
    end
  end

  test "equal integer and float phase values preserve evidence while actual edits invalidate it" do
    cold = sample(%{"state" => "cold", "load_ms" => 2500})
    assert {:ok, proposal} = Calibration.propose(document([cold]), now: @now)
    {profile, current} = installed(proposal)
    assert profile["prefill_tps"] === 500.0
    assert profile["decode_tps"] === 20.0
    assert profile["load_ms"] === 2500

    equivalent =
      Map.merge(profile, %{"prefill_tps" => 500, "decode_tps" => 20, "load_ms" => 2500.0})

    updated = Map.put(current, :model_profiles, %{"model" => equivalent})

    assert %{state: :current, reason: :matching_evidence} =
             Calibration.status(equivalent, updated, "model", now: @now)

    changed = Map.put(equivalent, "decode_tps", 21)
    updated = Map.put(current, :model_profiles, %{"model" => changed})

    assert %{state: :drifted, reason: :profile_changed} =
             Calibration.status(changed, updated, "model", now: @now)

    changed = Map.put(equivalent, "source_ref", equivalent["source_ref"] <> "-changed")
    updated = Map.put(current, :model_profiles, %{"model" => changed})

    assert %{state: :drifted, reason: :profile_changed} =
             Calibration.status(changed, updated, "model", now: @now)
  end

  test "legacy declarations remain unverified and malformed evidence cannot assert freshness" do
    assert %{state: :unverified, reason: :manual_declaration} =
             Calibration.status(%{}, backend(), "model", now: @now)

    assert %{state: :unverified, reason: :invalid_evidence} =
             Calibration.status(%{"calibration" => %{}}, backend(), "model", now: @now)

    assert {:ok, proposal} = Calibration.propose(document(), now: @now)
    evidence = proposal["profile"]["calibration"]

    for mutation <- [
          Map.put(evidence, "extra", 1),
          Map.put(evidence, "fingerprint", String.duplicate("a", 64)),
          Map.put(evidence, "sample_count", 2),
          Map.put(evidence, "expires_at", evidence["first_observed_at"]),
          Map.put(evidence, "warnings", []),
          Map.put(evidence, "token_basis", "estimated"),
          Map.put(evidence, "source_ref", String.duplicate("x", 513))
        ] do
      assert_raise ArgumentError, fn -> Calibration.validate_evidence!(mutation) end
    end
  end

  test "offline JSON decoding and term validation bound bytes nesting and samples" do
    json = Jason.encode!(document())
    assert {:ok, decoded} = Calibration.decode(json)
    assert decoded == document()
    assert {:ok, proposal} = Calibration.propose(json, now: @now)
    assert proposal["profile"]["decode_tps"] == 20.0

    assert {:error, _message} =
             Calibration.decode(String.duplicate("x", Calibration.max_bytes() + 1))

    assert {:error, _message} =
             Calibration.decode(String.duplicate("[", 1000) <> String.duplicate("]", 1000))

    assert {:error, _message} = Calibration.decode("{invalid secret-data}")

    assert {:error, _message} =
             Calibration.propose(document(List.duplicate(sample(), 2049)), now: @now)

    assert {:error, _message} =
             Calibration.propose(Map.put(document(), "credential", "never accepted"), now: @now)

    assert {:error, _message} =
             Calibration.propose(Map.put(document(), "source_ref", <<255>>), now: @now)

    assert {:error, _message} = Calibration.propose(document(), now: @now, max_age_seconds: 1)

    quoted = Map.put(document(), "source_ref", "literal [ brackets { and escaped \" quote")
    assert {:ok, _decoded} = Calibration.decode(Jason.encode!(quoted))
  end
end
