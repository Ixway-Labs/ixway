defmodule Ixway.Fleet.PlacementExplanationTest do
  use ExUnit.Case, async: true

  alias Ixway.Fleet.PlacementExplanation

  @first %{"backend" => "slow", "model" => "model"}
  @second %{"backend" => "fast", "model" => "model"}
  @cloud %{"backend" => "cloud", "model" => "model"}

  defp decision(mode \\ "shadow") do
    %{
      "intent" => "local-first",
      "feature_values" => %{
        "replica_placement" => %{
          "mode" => mode,
          "declared" => [@first, @second],
          "ranked" => [@second, @first],
          "local_first" => true,
          "pin_overrode" => false,
          "groups" => []
        }
      },
      "selected" => @first,
      "attempts" => [%{"target" => @first, "outcome" => %{"kind" => "relayed"}}]
    }
  end

  test "admission failures and eligibility exclusions have separate, sanitized explanations" do
    reasons =
      ~w(queue_full queue_timeout deployment_changed authorization_changed request_deadline stale_quote)

    outcomes =
      ~w(diverted diverted_slo engine_pressure saturated upstream_error build_error skipped incapable)

    exclusions =
      ~w(capability_class missing_capability residency_local_only cost_ceiling deployment_unavailable context_limit model_envelope key_not_allowed model_not_allowed)

    attempts =
      for reason <- reasons do
        %{"target" => @first, "outcome" => %{"kind" => "capacity", "reason" => reason}}
      end

    others =
      for kind <- outcomes ++ ["private-status"],
          do: %{"target" => @second, "outcome" => %{"kind" => kind}}

    excluded =
      for reason <- exclusions ++ ["private-cause"], do: %{"target" => @cloud, "reason" => reason}

    projection =
      decision("enforce")
      |> Map.merge(%{
        "attempts" => attempts ++ others,
        "excluded" => excluded,
        "constraints" => %{"max_cost_per_mtok" => 1.25, "residency" => "local_only"}
      })
      |> PlacementExplanation.explain()

    assert is_nil(projection.relayed)
    assert Enum.any?(projection.constraints, &String.contains?(&1, "$1.25"))
    {capacity, diversions} = Enum.split(projection.attempts, length(reasons))
    assert Enum.all?(capacity, &(&1.kind == "capacity" and is_binary(&1.detail)))
    assert length(Enum.uniq_by(capacity, & &1.detail)) == length(reasons)
    assert Enum.at(capacity, 3).detail =~ "authority changed"
    assert List.last(capacity).detail =~ "pricing quote"
    assert length(Enum.uniq_by(diversions, & &1.label)) == length(outcomes) + 1
    assert length(Enum.uniq_by(projection.exclusions, & &1.label)) == length(exclusions) + 1
    refute inspect(projection.exclusions) =~ "private-cause"
    refute List.last(diversions).label =~ "private-status"
  end

  test "calibration drift, telemetry failures and warmth remain separate facts" do
    reasons =
      ~w(manual_declaration expired deployment_changed profile_changed invalid_evidence future_measurement)

    facts =
      for {reason, idx} <- Enum.with_index(reasons) do
        %{
          "target" => @first,
          "profile_source" => "operator_declared_performance",
          "engine_workload_scope" => "gateway_only",
          "engine_capacity" => %{
            "status" => Enum.at(~w(disabled poll_failed revision_mismatch), idx)
          },
          "warm" => Enum.at([true, false], idx),
          "calibration" => %{"reason" => reason}
        }
      end

    record =
      put_in(decision(), ["feature_values", "replica_placement", "groups"], [%{"facts" => facts}])

    projected = PlacementExplanation.explain(record).facts
    assert length(Enum.uniq_by(projected, & &1.calibration.label)) == length(reasons)
    assert Enum.all?(projected, &is_nil(&1.predicted_ms))
    assert [manual, expired, changed | _] = projected
    assert manual.warm == "Loaded"
    assert manual.profile_source =~ "declared"
    assert manual.telemetry =~ "disabled"
    assert manual.scope =~ "gateway-only"
    assert expired.warm == "Not loaded"
    assert expired.telemetry =~ "failed"
    assert changed.telemetry =~ "another deployment"
    assert changed.warm == "Unknown"
  end

  test "lack of equivalence is a decline even when historical orders match" do
    unchanged =
      put_in(decision(), ["feature_values", "replica_placement", "ranked"], [@first, @second])

    assert PlacementExplanation.explain(unchanged).headline =~ "kept the first target"

    declined =
      put_in(
        unchanged,
        ["feature_values", "replica_placement", "fallback"],
        "no_equivalent_replica_group"
      )

    report = PlacementExplanation.explain(declined)
    assert report.declined
    refute report.changed
    assert report.headline =~ "No reviewed equivalent"
    assert report.next_steps != []
  end

  test "shadow changes explain proposal versus recorded relay without promising a speedup" do
    explanation = PlacementExplanation.explain(decision())
    assert explanation.mode == "shadow"
    assert explanation.changed
    assert explanation.declared.backend == "slow"
    assert explanation.proposed.backend == "fast"
    assert explanation.relayed.backend == "slow"
    assert explanation.headline =~ "not enforced"
    refute explanation.declined
  end

  test "a selected final attempt does not establish a relay or a cloud fallback" do
    failed =
      decision()
      |> Map.put("selected", @cloud)
      |> Map.put("attempts", [%{"target" => @cloud, "outcome" => %{"kind" => "connect_error"}}])

    explanation = PlacementExplanation.explain(failed)
    assert explanation.relayed == nil
    assert explanation.relay_label =~ "no relay was recorded"
    refute explanation.cloud_fallback
  end

  test "only a recorded local attempt preceding a relay to a known cloud destination counts" do
    routed =
      decision("enforce")
      |> Map.put("candidate_states", [
        Map.merge(@first, %{"location" => "local", "engine" => "ollama"}),
        Map.merge(@cloud, %{"location" => "cloud_or_unknown", "engine" => "cloud"})
      ])
      |> Map.put("attempts", [
        %{"target" => @first, "outcome" => %{"kind" => "capacity"}},
        %{"target" => @cloud, "outcome" => %{"kind" => "relayed"}}
      ])

    assert PlacementExplanation.explain(routed).cloud_fallback

    unknown =
      Map.update!(routed, "candidate_states", fn [local, cloud] ->
        [local, Map.put(cloud, "engine", "vllm")]
      end)

    refute PlacementExplanation.explain(unknown).cloud_fallback
    reversed = Map.update!(routed, "attempts", &Enum.reverse/1)
    refute PlacementExplanation.explain(reversed).cloud_fallback
  end

  test "pin overrides and incomplete orders are explicit" do
    pinned =
      update_in(decision(), ["feature_values", "replica_placement", "pin_overrode"], fn _ ->
        true
      end)

    explanation = PlacementExplanation.explain(pinned)
    assert explanation.headline =~ "session pin"
    assert explanation.next_steps != []

    incomplete =
      update_in(decision(), ["feature_values", "replica_placement", "ranked"], fn _ -> [] end)

    explanation = PlacementExplanation.explain(incomplete)
    refute explanation.comparable
    refute explanation.changed
    assert explanation.headline =~ "without a complete proposed order"
  end

  test "incomplete group evidence preserves a readable decline and actionable next steps" do
    declined =
      update_in(decision(), ["feature_values", "replica_placement", "groups"], fn _ ->
        [
          %{
            "fallback" => "incomplete_work_or_performance",
            "facts" => [
              %{
                "target" => @second,
                "predicted_ttft_ms" => nil,
                "engine_capacity" => %{"status" => "stale"},
                "gateway_work" => %{"complete" => false},
                "external_work_accounting" => "unknown_external_work",
                "remote_inflight" => 2,
                "dispatch" => %{"queued" => 1}
              }
            ]
          }
        ]
      end)

    explanation = PlacementExplanation.explain(declined)
    assert explanation.declined
    assert Enum.any?(explanation.reasons, &String.contains?(&1, "incomplete"))
    [fact] = explanation.facts
    assert fact.telemetry == "Stale at decision"
    assert fact.predicted_ms == nil
    assert Enum.any?(fact.limits, &String.contains?(&1, "Connected-peer"))
    assert Enum.any?(fact.limits, &String.contains?(&1, "gateway-only"))
    assert explanation.next_steps != []
  end

  test "observation age is anchored to the request, never today's engine state" do
    at = ~U[2026-10-01 12:00:00Z]

    observed =
      update_in(decision(), ["feature_values", "replica_placement", "groups"], fn _ ->
        [
          %{
            "facts" => [
              %{
                "target" => @first,
                "engine_capacity" => %{"status" => "ok", "observed_at" => "2026-10-01T11:59:59Z"}
              }
            ]
          }
        ]
      end)

    [fact] = PlacementExplanation.explain(observed, at).facts
    assert fact.observation_age_ms == 1000
    [unknown] = PlacementExplanation.explain(observed, ~U[2026-10-01 11:59:58Z]).facts
    assert unknown.observation_age_ms == nil
  end

  test "legacy and malformed records stay unknown and tolerate bare outcomes" do
    for value <- [nil, "old", %{}, %{"feature_values" => %{"replica_placement" => "old"}}] do
      explanation = PlacementExplanation.explain(value)
      refute explanation.recorded
      assert explanation.mode == "unrecorded"
      assert explanation.relayed == nil
    end

    old = %{"attempts" => [%{"target" => @first, "outcome" => "relayed"}]}
    assert PlacementExplanation.explain(old).relayed.backend == "slow"
  end

  test "arbitrary error details and secrets do not reach the projection" do
    secret = "secret-token-that-must-not-reach-fleet"

    malformed =
      decision()
      |> Map.put("attempts", [
        %{"target" => @first, "outcome" => %{"kind" => "connect_error", "reason" => secret}}
      ])
      |> put_in(["feature_values", "replica_placement", "fallback"], secret)

    explanation = PlacementExplanation.explain(malformed)
    refute inspect(explanation) =~ secret
    assert hd(explanation.attempts).label == "Connection failed before relay"
  end

  test "display truncation does not collapse distinct target identities" do
    prefix = String.duplicate("x", 200)
    original = %{"backend" => prefix <> "-a", "model" => "model"}
    proposal = %{"backend" => prefix <> "-b", "model" => "model"}

    distinct =
      decision()
      |> put_in(["feature_values", "replica_placement", "declared"], [original])
      |> put_in(["feature_values", "replica_placement", "ranked"], [proposal])

    assert PlacementExplanation.explain(distinct).changed
  end

  test "summary is bounded and separates proposals from evidence declines" do
    enforced = decision("enforce")
    unrecorded = %{}
    summary = PlacementExplanation.summarize([decision(), enforced, unrecorded])
    assert summary.sampled == 3
    assert summary.recorded == 2
    assert summary.shadow == 1
    assert summary.shadow_changed == 1
    assert summary.shadow_comparable == 1
    assert summary.enforced == 1
    assert summary.cloud_fallbacks == 0
    assert PlacementExplanation.summarize(List.duplicate(decision(), 200)).sampled == 100
  end

  test "atom-keyed structs have the same historical explanation contract" do
    explanation =
      PlacementExplanation.explain(%{
        feature_values: %{
          replica_placement: %{
            mode: :enforce,
            declared: [%{backend: "b", model: "m"}],
            ranked: [%{backend: "b", model: "m"}]
          }
        },
        constraints: %{capability: :frontier, residency: :local_only, slo_ms: 300},
        attempts: [%{target: %{backend: "b", model: "m"}, outcome: :relayed}]
      })

    assert explanation.mode == "enforce"
    assert explanation.relayed.backend == "b"
    assert "Reviewed model floor: frontier." in explanation.constraints
    assert "Local-only residency: cloud is ineligible." in explanation.constraints
  end

  test "calibration declines have useful explanations and recorded freshness and sample coverage" do
    for reason <-
          ~w(calibration_expired calibration_deployment_changed calibration_profile_changed calibration_incomplete_coverage calibration_invalid_evidence calibration_future_measurement) do
      calibrated =
        update_in(decision(), ["feature_values", "replica_placement", "groups"], fn _ ->
          [
            %{
              "facts" => [
                %{
                  "target" => @first,
                  "fallback" => reason,
                  "profile_source" => "operator_imported_engine_measurements",
                  "calibration" => %{
                    "reason" => "matching_evidence",
                    "sample_count" => 48,
                    "warnings" => ["short_warm_missing"],
                    "expires_at" => "2026-10-08T12:00:00Z"
                  }
                }
              ]
            }
          ]
        end)

      explanation = PlacementExplanation.explain(calibrated)
      assert explanation.declined
      refute explanation.reasons == ["The record carries an additional placement decline reason."]

      assert Enum.any?(explanation.next_steps, fn {label, _} ->
               String.contains?(label, "Import fresh measurements")
             end)

      [fact] = explanation.facts
      assert fact.profile_source == "Operator-imported engine measurements"
      assert fact.calibration.samples == 48
      assert fact.calibration.expires_at == "2026-10-08T12:00:00Z"
      assert fact.calibration.coverage_warnings == 1
    end
  end

  test "unknown calibration source and invalid expiry details are not exposed" do
    secret = "private-calibration-detail"

    record =
      update_in(decision(), ["feature_values", "replica_placement", "groups"], fn _ ->
        [
          %{
            "facts" => [
              %{
                "target" => @first,
                "profile_source" => secret,
                "calibration" => %{
                  "reason" => secret,
                  "expires_at" => secret,
                  "warnings" => [secret]
                }
              }
            ]
          }
        ]
      end)

    explanation = PlacementExplanation.explain(record)
    refute inspect(explanation) =~ secret
    [fact] = explanation.facts
    assert fact.calibration.expires_at == nil
  end
end
