defmodule Ixway.Gateway.ReplicaPlacementTest do
  use ExUnit.Case, async: false

  alias Ixway.Fleet.Calibration

  alias Ixway.Gateway.{
    Backend,
    Capability,
    Dispatch,
    InFlight,
    Intent,
    Registry,
    ReplicaPlacement,
    Router,
    RoutingDecision
  }

  alias Ixway.Operator.SettingsCache

  @model "placement-model"

  setup do
    Ixway.GlobalState.isolate()
    original = Registry.snapshot()

    on_exit(fn ->
      Registry.restore(original)
      Registry.reload()
    end)

    # Independent engines have distinct origins. Siblings of the small engine
    # share its endpoint as well as its physical resource group.
    for {id, rate, port} <- [{"placement-small", 100, 11_434}, {"placement-large", 1_000, 11_436}] do
      Registry.put_backend(%{backend(id, rate) | base_url: "http://127.0.0.1:#{port}"})
      Capability.put(id, @model, [:completion, :tools], :declared, :standard)
    end

    :ok
  end

  test "heterogeneous rates change replica placement while shadow preserves dispatch" do
    small = target("placement-small")
    large = target("placement-large")
    decision = decision([small, large])
    request = %{input_tokens: 1_000, max_output_tokens: 10}

    shadow = ReplicaPlacement.apply(decision, intent(:shadow), request)
    assert shadow.candidates == [small, large]
    assert shadow.feature_values.replica_placement["ranked"] == [large, small]

    enforced = ReplicaPlacement.apply(decision, intent(:enforce), request)
    assert enforced.candidates == [large, small]
    [group] = enforced.feature_values.replica_placement["groups"]
    assert Enum.map(group["facts"], & &1["predicted_ttft_ms"]) == [10_000.0, 1_000.0]
    assert Jason.encode!(RoutingDecision.to_map(enforced)) =~ "full_lease_input"
  end

  test "complete fresh engine calibration ranks replicas and records JSON-safe measurement provenance" do
    install_calibration("placement-small", 100)
    install_calibration("placement-large", 1_000)
    selected = decision([target("placement-small"), target("placement-large")])
    result = ReplicaPlacement.apply(selected, intent(:enforce), %{input_tokens: 1_000})
    assert result.candidates == [target("placement-large"), target("placement-small")]
    [group] = result.feature_values.replica_placement["groups"]
    assert group["fallback"] == nil

    assert Enum.all?(group["facts"], fn fact ->
             fact["profile_source"] == "operator_imported_engine_measurements" and
               fact["calibration"].state == :current and fact["calibration"].warnings == [] and
               fact["calibration"].sample_count == 64
           end)

    encoded = result |> RoutingDecision.to_map() |> Jason.encode!() |> Jason.decode!()
    [saved] = encoded["feature_values"]["replica_placement"]["groups"]
    assert hd(saved["facts"])["calibration"]["state"] == "current"
    assert hd(saved["facts"])["calibration"]["sample_count"] == 64
    assert hd(saved["facts"])["calibration"]["warnings"] == []
  end

  test "fresh but sparse warm-only measurements retain prior order with a coverage fallback" do
    install_calibration("placement-large", 1_000, sparse: true)
    selected = decision([target("placement-small"), target("placement-large")])
    result = ReplicaPlacement.apply(selected, intent(:enforce), %{input_tokens: 1_000})
    assert result.candidates == selected.candidates
    [group] = result.feature_values.replica_placement["groups"]
    assert group["fallback"] == "incomplete_work_or_performance"
    fact = Enum.find(group["facts"], &(&1["target"] == target("placement-large")))
    assert fact["predicted_ttft_ms"] == nil
    assert fact["fallback"] == "calibration_incomplete_coverage"
    assert fact["calibration"].state == :current
    assert "cold_load_unmeasured" in fact["calibration"].warnings
  end

  test "expired measurements retain prior order and disclose the expired calibration" do
    install_calibration("placement-large", 1_000, age_seconds: 8 * 24 * 60 * 60)
    selected = decision([target("placement-small"), target("placement-large")])
    result = ReplicaPlacement.apply(selected, intent(:enforce), %{input_tokens: 1_000})
    assert result.candidates == selected.candidates

    fact =
      result.feature_values.replica_placement["groups"]
      |> hd()
      |> Map.fetch!("facts")
      |> List.last()

    assert fact["predicted_ttft_ms"] == nil
    assert fact["fallback"] == "calibration_expired"
    assert fact["calibration"].state == :stale
  end

  test "manual numeric edits cannot keep attached imported calibration authoritative" do
    install_calibration("placement-large", 1_000)
    {:ok, current} = Registry.backend("placement-large")
    edited = put_in(current.model_profiles, [@model, "prefill_tps"], 10_000)
    Registry.put_backend(%{current | model_profiles: edited})
    selected = decision([target("placement-small"), target("placement-large")])
    result = ReplicaPlacement.apply(selected, intent(:enforce), %{input_tokens: 1_000})
    assert result.candidates == selected.candidates

    fact =
      result.feature_values.replica_placement["groups"]
      |> hd()
      |> Map.fetch!("facts")
      |> List.last()

    assert fact["predicted_ttft_ms"] == nil
    assert fact["fallback"] == "calibration_profile_changed"
    assert fact["calibration"].state == :drifted
  end

  test "changed endpoint and physical resource invalidate evidence without changing replica equivalence" do
    install_calibration("placement-large", 1_000)
    {:ok, current} = Registry.backend("placement-large")

    Registry.put_backend(%{
      current
      | base_url: "http://127.0.0.1:11435",
        resource_group: "placement-replaced-gpu"
    })

    selected = decision([target("placement-small"), target("placement-large")])
    result = ReplicaPlacement.apply(selected, intent(:enforce), %{input_tokens: 1_000})
    assert result.candidates == selected.candidates

    fact =
      result.feature_values.replica_placement["groups"]
      |> hd()
      |> Map.fetch!("facts")
      |> List.last()

    assert fact["predicted_ttft_ms"] == nil
    assert fact["fallback"] == "calibration_deployment_changed"
    assert fact["calibration"].state == :drifted
  end

  test "unrelated model and quality selections keep their original positions" do
    other = %{backend: "placement-small", model: "other-model"}
    Capability.put(other.backend, other.model, [:completion], :declared, :frontier)
    selected = decision([other, target("placement-small"), target("placement-large")])
    result = ReplicaPlacement.apply(selected, intent(:enforce), %{input_tokens: 1_000})
    assert result.candidates == [other, target("placement-large"), target("placement-small")]

    {:ok, large} = Registry.backend("placement-large")
    Registry.put_backend(%{large | deployment_revision: "different-revision"})
    result = ReplicaPlacement.apply(selected, intent(:enforce), %{input_tokens: 1_000})
    assert result.candidates == selected.candidates
    assert result.feature_values.replica_placement["groups"] == []
  end

  test "stale telemetry and unknown peer output work preserve original order" do
    selected = decision([target("placement-small"), target("placement-large")])

    states =
      List.update_at(
        selected.candidate_states,
        1,
        &Map.put(&1, "engine_capacity", %{"status" => "stale"})
      )

    result =
      ReplicaPlacement.apply(%{selected | candidate_states: states}, intent(:enforce), %{
        input_tokens: 100
      })

    assert result.candidates == selected.candidates

    assert hd(result.feature_values.replica_placement["groups"])["fallback"] ==
             "incomplete_work_or_performance"

    states =
      List.update_at(
        selected.candidate_states,
        1,
        &Map.merge(&1, %{"remote_inflight" => 1, "total_inflight" => 1})
      )

    result =
      ReplicaPlacement.apply(%{selected | candidate_states: states}, intent(:enforce), %{
        input_tokens: 100
      })

    assert result.candidates == selected.candidates
  end

  test "residency alone cannot establish shared engine load without a gateway-only assertion" do
    selected = decision([target("placement-small"), target("placement-large")])

    states =
      Enum.map(selected.candidate_states, fn state ->
        Map.merge(state, %{
          "engine_workload_scope" => "shared",
          "engine_capacity" => %{"status" => "ok", "warm_models" => [@model]}
        })
      end)

    request = %{input_tokens: 100}

    shared =
      ReplicaPlacement.apply(%{selected | candidate_states: states}, intent(:enforce), request)

    assert shared.candidates == selected.candidates
    facts = hd(shared.feature_values.replica_placement["groups"])["facts"]
    assert Enum.all?(facts, &(&1["external_work_accounting"] == "unknown_external_work"))
    assert Enum.all?(facts, &is_nil(&1["predicted_ttft_ms"]))

    asserted = Enum.map(states, &Map.put(&1, "engine_workload_scope", "gateway_only"))

    result =
      ReplicaPlacement.apply(%{selected | candidate_states: asserted}, intent(:enforce), request)

    assert hd(result.candidates) == target("placement-large")

    assert Enum.all?(
             hd(result.feature_values.replica_placement["groups"])["facts"],
             &(&1["external_work_accounting"] == "operator_asserted_gateway_only_resource")
           )
  end

  test "running plus queued engine requests exceeding gateway leases is unaccounted external work" do
    selected = decision([target("placement-small"), target("placement-large")])

    states =
      Enum.map(selected.candidate_states, fn state ->
        Map.merge(state, %{
          "inflight" => 1,
          "total_inflight" => 1,
          "gateway_work" => %{
            "complete" => true,
            "input_tokens" => 100,
            "output_token_bound" => 50
          },
          "engine_workload_scope" => "shared",
          "engine_capacity" => %{
            "status" => "ok",
            "queued_requests" => 1,
            "running_requests" => 1,
            "waiting_uncached_tokens" => 100
          }
        })
      end)

    result =
      ReplicaPlacement.apply(%{selected | candidate_states: states}, intent(:enforce), %{
        input_tokens: 100
      })

    assert result.candidates == selected.candidates

    assert hd(result.feature_values.replica_placement["groups"])["fallback"] ==
             "incomplete_work_or_performance"
  end

  test "known queued output work can move a request away from the faster replica" do
    selected = decision([target("placement-large"), target("placement-small")])

    states =
      List.update_at(
        selected.candidate_states,
        0,
        &Map.merge(&1, %{
          "inflight" => 1,
          "total_inflight" => 1,
          "gateway_work" => %{
            "complete" => true,
            "input_tokens" => 10_000,
            "output_token_bound" => 10_000
          }
        })
      )

    result =
      ReplicaPlacement.apply(%{selected | candidate_states: states}, intent(:enforce), %{
        input_tokens: 100
      })

    assert hd(result.candidates) == target("placement-small")
  end

  test "placement cannot divide serialized resource work by the engine's larger concurrency" do
    configure_dispatch(%{
      "placement-large" => %{"limit" => 1, "node_limits" => %{Atom.to_string(node()) => 1}}
    })

    {:ok, large} = Registry.backend("placement-large")
    Registry.put_backend(%{large | max_parallel: 8})
    selected = decision([target("placement-large"), target("placement-small")])

    states =
      List.update_at(selected.candidate_states, 0, fn state ->
        Map.merge(state, %{
          "max_parallel" => 8,
          "dispatch" => %{
            "global_limit" => Dispatch.policy("placement-large")["limit"],
            "per_node_limit" => 1,
            "policy_scope" => "static_cluster",
            "queued" => 0
          },
          "engine_capacity" => %{"status" => "disabled", "max_running_requests" => 16},
          "inflight" => 1,
          "total_inflight" => 1,
          "gateway_work" => %{
            "complete" => true,
            "input_tokens" => 0,
            "output_token_bound" => 5_000
          }
        })
      end)

    result =
      ReplicaPlacement.apply(%{selected | candidate_states: states}, intent(:enforce), %{
        input_tokens: 100
      })

    assert result.candidates == [target("placement-small"), target("placement-large")]
    [busy | _] = hd(result.feature_values.replica_placement["groups"])["facts"]
    assert busy["predicted_ttft_ms"] == 5_100.0
    assert busy["effective_parallelism"] == 1
    assert busy["dispatch_global_limit"] == 1
  end

  test "candidate evidence records global Dispatch capacity rather than a local node allowance" do
    local = Atom.to_string(node())
    configure_dispatch(%{"placement-large" => %{"limit" => 4, "node_limits" => %{local => 1}}})

    configured = intent(:enforce)
    Registry.put_intent(configured)
    assert {:ok, result} = Router.route(configured.name, routing_features: %{input_tokens: 100})
    state = Enum.find(result.candidate_states, &(&1["backend"] == "placement-large"))
    assert state["dispatch"]["global_limit"] == Dispatch.policy("placement-large")["limit"]
    assert state["dispatch"]["global_limit"] == 4
    assert state["dispatch"]["per_node_limit"] == 1
    assert state["dispatch"]["policy_scope"] == "static_cluster"
  end

  test "bare static limits remain node admission facts rather than engine global capacity" do
    configure_dispatch(%{"placement-large" => %{"limit" => 1, "node_limits" => %{}}})
    {:ok, large} = Registry.backend("placement-large")
    Registry.put_backend(%{large | max_parallel: 8})
    configured = intent(:enforce)
    Registry.put_intent(configured)

    assert {:ok, result} = Router.route(configured.name, routing_features: %{input_tokens: 100})
    state = Enum.find(result.candidate_states, &(&1["backend"] == "placement-large"))
    assert state["dispatch"]["global_limit"] == nil
    assert state["dispatch"]["per_node_limit"] == 1
    assert state["dispatch"]["policy_scope"] == "per_node"
    facts = hd(result.feature_values.replica_placement["groups"])["facts"]
    fact = Enum.find(facts, &(&1["target"] == target("placement-large")))
    assert fact["effective_parallelism"] == 8
    assert fact["dispatch_global_limit"] == nil
    assert fact["dispatch_per_node_limit"] == 1
    assert fact["dispatch_policy_scope"] == "per_node"
  end

  test "dynamic allocation records its global ceiling without treating a grant as engine capacity" do
    configure_dispatch(%{"placement-large" => %{"limit" => 4, "dynamic" => true}})
    configured = intent(:enforce)
    Registry.put_intent(configured)
    assert {:ok, result} = Router.route(configured.name, routing_features: %{input_tokens: 100})
    state = Enum.find(result.candidate_states, &(&1["backend"] == "placement-large"))
    assert state["dispatch"]["global_limit"] == 4
    assert state["dispatch"]["per_node_limit"] == nil
    assert state["dispatch"]["policy_scope"] == "dynamic_cluster"
  end

  defp configure_dispatch(policies) do
    previous = :ets.lookup(SettingsCache.table(), "routing.dispatch")

    on_exit(fn ->
      SettingsCache.delete("routing.dispatch")

      for {key, value} <- previous,
          do: SettingsCache.put(%Ixway.Operator.Setting{key: key, value: value})
    end)

    SettingsCache.put(%Ixway.Operator.Setting{
      key: "routing.dispatch",
      value: %{"value" => policies}
    })
  end

  test "local first never crosses a strategy-selected quality class" do
    cloud = backend("placement-cloud", 2_000) |> Map.put(:location, :cloud)
    Registry.put_backend(cloud)
    Capability.put(cloud.id, @model, [:completion], :declared, :frontier)
    selected = decision([target(cloud.id), target("placement-small")])

    assert ReplicaPlacement.apply(selected, %{intent(:enforce) | local_first: true}, %{
             input_tokens: 100
           }).candidates == selected.candidates

    Capability.put(cloud.id, @model, [:completion], :declared, :standard)

    result =
      ReplicaPlacement.apply(selected, %{intent(:enforce) | local_first: true}, %{
        input_tokens: 100
      })

    assert hd(result.candidates) == target("placement-small")
  end

  test "the existing session pin remains authoritative and its override is recorded" do
    targets = [target("placement-small"), target("placement-large")]
    pinned_intent = %Intent{intent(:enforce) | targets: targets, pin: true}
    Registry.put_intent(pinned_intent)

    assert {:ok, first} =
             Router.route(pinned_intent.name,
               session_id: "placement-pin",
               routing_features: %{input_tokens: 0}
             )

    assert first.selected == hd(targets)

    assert {:ok, second} =
             Router.route(pinned_intent.name,
               session_id: "placement-pin",
               routing_features: %{input_tokens: 100}
             )

    assert second.selected == hd(targets)
    assert second.feature_values.replica_placement["pin_overrode"] == true
  end

  test "cooldown filtering is not attributed to a pin when pinning is disabled" do
    configured = intent(:enforce)
    Registry.put_intent(configured)
    Registry.cooldown("placement-large", 60_000)

    assert {:ok, result} =
             Router.route(configured.name,
               session_id: "placement-unpinned-cooldown",
               routing_features: %{input_tokens: 100}
             )

    assert result.selected == target("placement-small")
    assert hd(result.feature_values.replica_placement["ranked"]) == target("placement-large")
    assert result.feature_values.replica_placement["pin_overrode"] == false
    assert %{target: target("placement-large"), reason: :cooldown} in result.excluded
  end

  test "bounded live work exposes missing output bounds instead of zero work" do
    lease =
      InFlight.checkout("placement-small", %{
        request_id: "placement-work",
        session_id: nil,
        requested_model: @model,
        resolved_model: @model,
        backend_id: "placement-small",
        stream: false,
        started_at: DateTime.utc_now(),
        input_tokens: 100,
        max_output_tokens: 50
      })

    assert InFlight.work_summary("placement-small") == %{
             "complete" => true,
             "input_tokens" => 100,
             "output_token_bound" => 50
           }

    unknown = InFlight.checkout("placement-small")
    refute InFlight.work_summary("placement-small")["complete"]
    InFlight.checkin(unknown)
    InFlight.checkin(lease)
    assert InFlight.work_summary("placement-small")["output_token_bound"] == 0
  end

  test "work on a sibling endpoint sharing a GPU is unknown work, never an idle replica" do
    {:ok, small} = Registry.backend("placement-small")
    Registry.put_backend(%{small | resource_group: "placement-shared-gpu"})

    sibling =
      backend("placement-sibling", 100) |> Map.put(:resource_group, "placement-shared-gpu")

    Registry.put_backend(sibling)
    held = InFlight.checkout(sibling.id)
    configured = intent(:enforce)
    Registry.put_intent(configured)
    assert {:ok, decision} = Router.route(configured.name, routing_features: %{input_tokens: 100})
    state = Enum.find(decision.candidate_states, &(&1["backend"] == small.id))
    assert state["inflight"] == 0
    assert state["resource_total_inflight"] == 1

    assert hd(decision.feature_values.replica_placement["groups"])["fallback"] ==
             "incomplete_work_or_performance"

    assert decision.selected == target(small.id)
    InFlight.checkin(held)
  end

  test "a removed sibling's unfinished work remains unknown resource work" do
    {:ok, small} = Registry.backend("placement-small")
    Registry.put_backend(%{small | resource_group: "placement-retired-gpu"})

    sibling =
      backend("placement-retired", 100)
      |> Map.put(:resource_group, "placement-retired-gpu")

    Registry.put_backend(sibling)
    held = InFlight.checkout(sibling.id)

    try do
      Registry.delete_backend(sibling.id)
      assert Registry.backend(sibling.id) == :error
      configured = intent(:enforce)
      Registry.put_intent(configured)
      assert {:ok, result} = Router.route(configured.name, routing_features: %{input_tokens: 100})
      assert result.candidates == [target(small.id), target("placement-large")]
      state = Enum.find(result.candidate_states, &(&1["backend"] == small.id))
      assert state["resource_total_inflight"] == 1
      assert state["resource_local_inflight"] == 1
      assert [group] = result.feature_values.replica_placement["groups"]
      fact = Enum.find(group["facts"], &(&1["target"] == target(small.id)))
      assert fact["predicted_ttft_ms"] == nil
      assert group["fallback"] == "incomplete_work_or_performance"
    after
      InFlight.checkin(held)
    end
  end

  test "a hard reservation without a corresponding resource lease declines placement" do
    selected = decision([target("placement-small"), target("placement-large")])

    states =
      List.update_at(selected.candidate_states, 1, fn state ->
        Map.merge(state, %{
          "resource_local_inflight" => 0,
          "dispatch" => %{"active" => 1, "queued" => 0}
        })
      end)

    result =
      ReplicaPlacement.apply(%{selected | candidate_states: states}, intent(:enforce), %{
        input_tokens: 100
      })

    assert result.candidates == selected.candidates
    facts = hd(result.feature_values.replica_placement["groups"])["facts"]
    assert List.last(facts)["predicted_ttft_ms"] == nil
  end

  defp backend(id, rate) do
    %Backend{
      id: id,
      dialect: :anthropic,
      engine: :ollama,
      location: :local,
      base_url: "http://127.0.0.1:11434",
      models: [@model],
      max_parallel: 1,
      replica_group: "placement-pair",
      deployment_revision: "deployment-v1",
      model_profiles: %{
        @model => %{
          "revision" => "weights-v1",
          "quantization" => "q4",
          "context_tokens" => 32_768,
          "prefill_tps" => rate,
          "decode_tps" => rate,
          "load_ms" => 0
        }
      }
    }
  end

  defp install_calibration(id, rate, opts \\ []) do
    {:ok, current} = Registry.backend(id)
    current = %{current | resource_group: id <> "-resource"}
    now = DateTime.utc_now()
    observed = DateTime.add(now, -Keyword.get(opts, :age_seconds, 60), :second)

    samples =
      for input <- [1024, 4096],
          output <- [128, 512],
          concurrency <- [1, 2],
          state <- ["cold", "warm"],
          repeat <- 1..4 do
        %{
          "id" => "#{input}-#{output}-#{concurrency}-#{state}-#{repeat}",
          "observed_at" => DateTime.to_iso8601(observed),
          "input_tokens" => input,
          "output_tokens" => output,
          "prefill_ms" => input / rate * 1_000,
          "decode_ms" => output / rate * 1_000,
          "load_ms" => 0,
          "concurrency" => concurrency,
          "state" => state,
          "cache_state" => "uncached",
          "token_source" => "engine",
          "timing_source" => "engine"
        }
      end

    samples =
      if Keyword.get(opts, :sparse, false),
        do: [samples |> Enum.find(&(&1["state"] == "warm")) |> Map.delete("load_ms")],
        else: samples

    document = %{
      "schema_version" => 1,
      "identity" => Calibration.identity(current, @model),
      "source_ref" => "placement-regression-#{id}",
      "samples" => samples
    }

    assert {:ok, proposal} = Calibration.propose(document, now: now)
    profile = proposal["profile"] |> Jason.encode!() |> Jason.decode!()
    Registry.put_backend(%{current | model_profiles: %{@model => profile}})
  end

  defp target(id), do: %{backend: id, model: @model}

  defp intent(mode),
    do: %Intent{
      name: "ixway/placement-test",
      capability: :standard,
      targets: [target("placement-small"), target("placement-large")],
      placement: mode,
      pin: false,
      strategy: {Ixway.Gateway.Routing.Declared, []}
    }

  defp decision(targets) do
    %RoutingDecision{
      candidates: targets,
      candidate_states:
        Enum.map(targets, fn target ->
          %{
            "backend" => target.backend,
            "model" => target.model,
            "inflight" => 0,
            "remote_inflight" => 0,
            "total_inflight" => 0,
            "max_parallel" => 1,
            "accounting_available" => true,
            "dispatch" => %{"queued" => 0},
            "engine_capacity" => %{"status" => "disabled"},
            "gateway_work" => %{
              "complete" => true,
              "input_tokens" => 0,
              "output_token_bound" => 0
            }
          }
        end)
    }
  end
end
