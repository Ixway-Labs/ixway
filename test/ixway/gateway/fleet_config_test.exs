defmodule Ixway.Gateway.FleetConfigTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.{Backend, FleetConfig, Intent}
  alias Ixway.Operator.GatewayConfig

  defp backend(overrides \\ %{}) do
    %{
      id: "local",
      engine: :ollama,
      dialect: :openai_chat,
      base_url: "http://localhost:11434",
      models: ["model"]
    }
    |> Map.merge(overrides)
    |> Backend.from_config!()
  end

  test "explicit deployment location overrides runtime and unknown never claims local" do
    assert Backend.local?(backend())
    refute Backend.local?(backend(%{location: :cloud}))
    refute Backend.local?(backend(%{location: :unknown}))
    assert Backend.local?(backend(%{engine: :cloud, location: :local}))
    refute Backend.local?(backend(%{engine: :bedrock}))
    refute Backend.local?(backend(%{engine: :vertex}))
  end

  test "old topology fields retain passive defaults and distinct backend reservations" do
    value = backend()
    assert value.lifecycle == :ready
    assert value.telemetry == nil
    assert value.model_profiles == %{}
    assert Backend.capacity_key(value) == "local"
    assert Backend.capacity_key(backend(%{resource_group: "gpu-a"})) == "resource:gpu-a"
  end

  test "hot-reloaded backend maps receive the current fleet defaults" do
    previous =
      backend()
      |> Map.drop([
        :location,
        :resource_group,
        :replica_group,
        :deployment_revision,
        :telemetry,
        :lifecycle,
        :model_profiles
      ])

    current = Backend.normalize(previous)
    assert current.lifecycle == :ready
    assert current.model_profiles == %{}
    assert current.resource_group == nil
  end

  test "direct application topology rejects malformed declared capacity" do
    for invalid <- [0, -1, 1.5, "4"] do
      assert_raise ArgumentError, fn -> backend(%{max_parallel: invalid}) end
    end
  end

  test "unsupported adapters are refused before protected membership can be saved" do
    protected = %{resource_authority: :qualified_v1, resource_group: "private-fixture"}
    assert backend(protected).resource_authority == :qualified_v1

    for adapter <- [%{provider: :ollama}, %{transport_provider: :openai}, %{auth: :provider}] do
      assert_raise ArgumentError, ~r/choose Provider Custom endpoint/, fn ->
        backend(Map.merge(protected, adapter))
      end
    end
  end

  test "telemetry is bounded and cannot forward endpoint auth across origins" do
    value = backend(%{telemetry: %{"enabled" => true}})
    assert value.telemetry["adapter"] == "ollama"
    assert value.telemetry["interval_ms"] == 1_000
    assert value.telemetry["workload_scope"] == "shared"

    exclusive = backend(%{telemetry: %{enabled: true, workload_scope: :gateway_only}})
    assert exclusive.telemetry["workload_scope"] == "gateway_only"

    for url <- [
          "http://other.test:11434/metrics",
          "http://localhost:9000/metrics",
          "http://user:pass@localhost:11434/metrics",
          "http://localhost:11434/metrics?secret=x"
        ] do
      assert_raise ArgumentError, fn ->
        backend(%{telemetry: %{"enabled" => true, "url" => url}})
      end
    end

    for invalid <- [
          %{"enabled" => "true"},
          %{"interval_ms" => 0},
          %{"adapter" => "mystery", "enabled" => true},
          %{"stale_ms" => 100},
          %{"timeout_ms" => 100_000},
          %{"workload_scope" => "exclusive_probably"},
          %{"extra" => true},
          %{:enabled => false, "enabled" => true}
        ] do
      assert_raise ArgumentError, fn -> backend(%{telemetry: invalid}) end
    end
  end

  test "deployment profiles retain source without inventing a quality class" do
    profile = %{
      "context_tokens" => 8192,
      "prefill_tps" => 500,
      "decode_tps" => 20,
      "load_ms" => 2500,
      "revision" => "weights-v1",
      "quantization" => "Q4",
      "source_ref" => "operator-calibration"
    }

    value = backend(%{model_profiles: %{"model" => profile}})
    assert Backend.model_profile(value, "model") == profile
    assert Backend.model_profile(value, "missing") == %{}

    for invalid <- [
          %{"prefill_tps" => 0},
          %{"decode_tps" => -1},
          %{"context_tokens" => 0},
          %{"load_ms" => -1},
          %{"class" => "frontier"},
          %{:prefill_tps => 1, "prefill_tps" => 2}
        ] do
      assert_raise ArgumentError, fn -> backend(%{model_profiles: %{"model" => invalid}}) end
    end
  end

  test "shared hardware costs cannot be declared twice with conflicting facts" do
    a = backend(%{resource_group: "gpu", cost_model: %{capital_usd: 1000}})
    b = backend(%{id: "other", resource_group: "gpu", cost_model: %{capital_usd: 1000}})
    assert FleetConfig.validate_groups!([a, b]) == :ok

    equivalent =
      backend(%{id: "equivalent", resource_group: "gpu", cost_model: %{"capital_usd" => 1000.0}})

    assert equivalent.cost_model == %{capital_usd: 1000.0}
    assert FleetConfig.validate_groups!([a, equivalent]) == :ok

    assert_raise ArgumentError, ~r/move routing.dispatch limits/, fn ->
      FleetConfig.validate_groups!([a], %{"local" => %{"limit" => 1}})
    end

    assert FleetConfig.validate_groups!([a], %{
             "local" => %{"limit" => 1},
             "resource:gpu" => %{"limit" => 1}
           }) == :ok

    assert_raise ArgumentError, ~r/cost declarations must agree/, fn ->
      FleetConfig.validate_groups!([a, %{b | cost_model: %{capital_usd: 2000}}])
    end

    assert_raise ArgumentError, ~r/collides/, fn ->
      FleetConfig.validate_groups!([a, %{b | id: "resource:gpu"}])
    end
  end

  test "hardware declarations retain incomplete facts but refuse impossible values" do
    assert backend(%{cost_model: %{capital_usd: 1000}}).cost_model == %{capital_usd: 1000}

    for invalid <- [
          %{idle_watts: -1},
          %{peak_watts: "100"},
          %{amortization_months: 0},
          %{idle_watts: 200, peak_watts: 100},
          %{:capital_usd => 1, "capital_usd" => 2}
        ] do
      assert_raise ArgumentError, fn -> backend(%{cost_model: invalid}) end
    end
  end

  test "placement and local-first decode through the persisted topology contract" do
    document = %{
      "backends" => [
        %{
          "id" => "local",
          "engine" => "ollama",
          "dialect" => "openai_chat",
          "base_url" => "http://localhost:11434",
          "models" => ["model"],
          "location" => "local",
          "resource_group" => "gpu",
          "replica_group" => "model-pool",
          "deployment_revision" => "v1",
          "model_profiles" => %{"model" => %{"context_tokens" => 8192}},
          "telemetry" => %{"enabled" => true}
        }
      ],
      "intents" => [
        %{
          "name" => "ixway/local",
          "capability" => "standard",
          "placement" => "enforce",
          "local_first" => true,
          "pin" => false,
          "targets" => [%{"backend" => "local", "model" => "model"}]
        }
      ]
    }

    assert {:ok, canonical} = GatewayConfig.validate(document)
    runtime = GatewayConfig.to_runtime!(canonical)
    assert [%{resource_group: "gpu", location: :local}] = runtime[:backends]
    assert [%{placement: :enforce, local_first: true} = intent] = runtime[:intents]
    assert %Intent{placement: :enforce} = Intent.from_config!(intent)
  end

  test "inert local-first declarations and unknown placement modes are refused" do
    base = %{
      name: "ixway/test",
      capability: :standard,
      targets: [%{backend: "local", model: "model"}]
    }

    assert_raise ArgumentError, ~r/local_first requires/, fn ->
      Intent.from_config!(Map.put(base, :local_first, true))
    end

    assert_raise ArgumentError, ~r/placement must/, fn ->
      Intent.from_config!(Map.put(base, :placement, :automatic))
    end
  end
end
