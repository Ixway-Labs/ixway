defmodule Ixway.Gateway.IntentTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Intent

  test "conditional fallback models belong to the pool and leave a primary model" do
    primary = %{backend: "primary", model: "a"}
    reserve = %{backend: "reserve", model: "b"}
    config = %{name: "ixway/fallback", capability: :standard, targets: [primary, reserve]}

    intent =
      Intent.from_config!(Map.put(config, :fallbacks, %{safety: reserve, capacity: reserve}))

    assert intent.fallbacks == %{safety: reserve, capacity: reserve}

    for fallbacks <- [
          %{unknown: reserve},
          %{safety: %{backend: "outside", model: "c"}},
          %{safety: primary, capacity: reserve}
        ] do
      assert_raise ArgumentError, fn ->
        Intent.from_config!(Map.put(config, :fallbacks, fallbacks))
      end
    end
  end

  test "freezes capability vocabulary apart from provider reasoning effort" do
    intent =
      Intent.from_config!(%{
        name: "ixway/frontier",
        capability: :frontier,
        latency: :interactive,
        residency: :local_only,
        targets: [%{backend: "local", model: "model-a"}]
      })

    assert intent.capability == :frontier
    refute Map.has_key?(Map.from_struct(intent), :effort)
    assert Intent.slo_ms(intent) == 2_000
  end

  test "rejects ordinary concrete ids as intent names" do
    assert_raise ArgumentError, ~r/must start with ixway\/ or claude-ixway-/, fn ->
      Intent.from_config!(%{
        name: "claude-opus-5",
        capability: :frontier,
        targets: [%{backend: "cloud", model: "claude-opus-5"}]
      })
    end
  end

  test "parses the frozen override headers and required capability list" do
    headers = %{
      "x-ixway-capability" => "standard",
      "x-ixway-residency" => "local_only",
      "x-ixway-latency-slo-ms" => "8000",
      "x-ixway-max-cost-per-mtok" => "3.25",
      "x-ixway-required-capabilities" => "tools, vision"
    }

    assert {:ok, constraints} = Intent.parse_headers(headers)
    assert constraints.capability == :standard
    assert constraints.residency == :local_only
    assert constraints.slo_ms == 8_000
    assert Decimal.equal?(constraints.max_cost_per_mtok, Decimal.new("3.25"))
    assert constraints.required_capabilities == [:tools, :vision]
  end

  test "defaults to the declared strategy, shadow mode, and a session pin" do
    intent =
      Intent.from_config!(%{
        name: "ixway/frontier",
        capability: :frontier,
        targets: [%{backend: "local", model: "model-a"}]
      })

    assert intent.strategy == {Ixway.Gateway.Routing.Declared, []}
    assert intent.mode == :shadow
    assert intent.pin == true
  end

  test "a strategy that cannot rank is a boot error, not a request-time surprise" do
    assert_raise ArgumentError, ~r/does not export rank\/3/, fn ->
      Intent.from_config!(%{
        name: "ixway/frontier",
        capability: :frontier,
        strategy: {Ixway.Gateway.Intent, []},
        targets: [%{backend: "local", model: "model-a"}]
      })
    end

    assert_raise ArgumentError, ~r/strategy must be \{module, opts\}/, fn ->
      Intent.from_config!(%{
        name: "ixway/frontier",
        capability: :frontier,
        strategy: Ixway.Gateway.Routing.Declared,
        targets: [%{backend: "local", model: "model-a"}]
      })
    end
  end

  test "an unknown routing mode fails closed at boot" do
    assert_raise ArgumentError, ~r/mode must be one of/, fn ->
      Intent.from_config!(%{
        name: "ixway/frontier",
        capability: :frontier,
        mode: :advisory,
        targets: [%{backend: "local", model: "model-a"}]
      })
    end
  end

  test "invalid hard-constraint headers fail closed" do
    assert {:error, {:invalid_intent_header, "x-ixway-residency"}} =
             Intent.parse_headers(%{"x-ixway-residency" => "nearby"})

    assert {:error, {:invalid_intent_header, "x-ixway-required-capabilities"}} =
             Intent.parse_headers(%{"x-ixway-required-capabilities" => "tools,magic"})
  end

  describe "requested_tier (ADR-0088)" do
    test "defaults to :floor, so the requested model's class stays a floor" do
      intent = build!(%{})

      assert intent.requested_tier == :floor

      constraints = Intent.constraints(intent, no_headers(), [], :frontier)

      assert constraints.capability == :frontier
      assert constraints.capability_source == :requested_model
      refute Map.has_key?(constraints, :requested_tier)
      refute Map.has_key?(constraints, :requested_class)
    end

    test ":hint builds with mode :enforce" do
      intent = build!(%{mode: :enforce, requested_tier: :hint})

      assert intent.requested_tier == :hint
      assert intent.mode == :enforce
    end

    test ":hint under shadow fails at boot, naming both fields and the intent" do
      # Decision 2: waiving the floor with no strategy enforced dispatches
      # declared order with nothing deciding the tier, which is the downgrade
      # ADR-0083 exists to prevent. It must fail where an operator sees it.
      error =
        assert_raise ArgumentError, fn ->
          build!(%{mode: :shadow, requested_tier: :hint})
        end

      assert error.message =~ "ixway/frontier"
      assert error.message =~ "requested_tier :hint"
      assert error.message =~ "mode :enforce"
    end

    test "an unknown requested_tier fails closed at boot" do
      assert_raise ArgumentError, ~r/requested_tier must be one of/, fn ->
        build!(%{mode: :enforce, requested_tier: :suggestion})
      end
    end

    test "under :hint the requested class is recorded and never merged" do
      intent = build!(%{mode: :enforce, requested_tier: :hint})

      constraints = Intent.constraints(intent, no_headers(), [], :frontier)

      # The intent's own class stands, so the whole pool reaches the strategy.
      assert constraints.capability == :standard
      assert constraints.requested_tier == :hint
      assert constraints.requested_class == :frontier
      # Decision 3: no floor was supplied, so nothing may claim one.
      assert constraints.capability_source == :intent
    end

    test "an x-ixway-capability header keeps its ADR-0083 meaning under :hint" do
      intent = build!(%{mode: :enforce, requested_tier: :hint})
      {:ok, overrides} = Intent.parse_headers(%{"x-ixway-capability" => "frontier"})

      constraints = Intent.constraints(intent, overrides, [], :frontier)

      assert constraints.capability == :frontier
      assert constraints.capability_source == :header
      assert constraints.requested_class == :frontier
    end

    test "an intent named by the client carries no requested class either way" do
      # The waiver is about the default path. A client naming an intent asked
      # for the pool, so there is no class to record and none to waive.
      for tier <- [%{}, %{mode: :enforce, requested_tier: :hint}] do
        constraints = Intent.constraints(build!(tier), no_headers(), [], nil)

        refute Map.has_key?(constraints, :requested_tier)
        refute Map.has_key?(constraints, :capability_source)
      end
    end
  end

  defp build!(config) do
    Intent.from_config!(
      Map.merge(
        %{
          name: "ixway/frontier",
          capability: :standard,
          targets: [%{backend: "local", model: "model-a"}]
        },
        config
      )
    )
  end

  defp no_headers do
    {:ok, overrides} = Intent.parse_headers(%{})
    overrides
  end
end
