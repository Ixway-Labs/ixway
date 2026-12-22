defmodule Ixway.Gateway.FallbackTest do
  use ExUnit.Case, async: true
  alias Ixway.Gateway.Fallback

  @moduletag obligation: "routing.fallback"

  @tag scenario: "billing"
  test "successful refusal inspection cannot bypass a money budget, quote or host usage permit" do
    primary = %{backend: "a", model: "primary"}
    reserve = %{backend: "b", model: "reserve"}

    decision = %{
      candidates: [primary, reserve],
      feature_values: %{conditional_fallbacks: %{safety: reserve}}
    }

    key = %{budget_usd: nil}
    assert Fallback.inspect_refusal?(decision, key, primary, nil)

    refute Fallback.inspect_refusal?(
             decision,
             %{key | budget_usd: Decimal.new("5")},
             primary,
             nil
           )

    refute Fallback.inspect_refusal?(decision, key, primary, %{"permit" => "host"})

    refute Fallback.inspect_refusal?(
             %{decision | feature_values: Map.put(decision.feature_values, :quote, %{})},
             key,
             primary,
             nil
           )

    refute Fallback.inspect_refusal?(decision, key, reserve, nil)
  end

  @tag scenario: "filters"
  test "a quote or filter that removes a reserve cannot be bypassed by its saved policy" do
    primary = %{backend: "a", model: "primary"}
    reserve = %{backend: "b", model: "reserve"}

    decision = %{
      candidates: [primary],
      feature_values: %{conditional_fallbacks: %{safety: reserve}}
    }

    assert Fallback.target(decision, :safety, []) == nil
    assert Fallback.primary_candidates(decision) == [primary]

    allowed = %{decision | candidates: [primary, reserve]}
    assert Fallback.target(allowed, :safety, []) == reserve
    assert Fallback.target(allowed, :safety, [%{target: reserve}]) == nil
    assert Fallback.target(allowed, :capacity, []) == nil
  end

  @tag scenario: "reserved"
  test "keeps reserves out of ranking even when both triggers share one reserve" do
    a = %{backend: "a", model: "first"}
    b = %{backend: "b", model: "second"}
    c = %{backend: "c", model: "last"}
    intent = %{name: "overflow", targets: [a, b, c], fallbacks: %{safety: b, capacity: b}}
    assert ^intent = Fallback.validate!(intent)
    assert Fallback.primary_targets(intent) == [a, c]

    decision = %{
      candidates: [c, b, a],
      feature_values: %{conditional_fallbacks: intent.fallbacks}
    }

    assert Fallback.primary_candidates(decision) == [c, a]
    assert Fallback.target(decision, :capacity, [%{target: a}]) == b
    assert Fallback.target(decision, :safety, [%{target: a}, %{target: b}]) == nil
    assert Fallback.primary_candidates(%{decision | feature_values: %{}}) == [c, b, a]
  end

  @tag scenario: "invalid"
  test "rejects unknown triggers, outside targets and entirely reserved pools" do
    target = %{backend: "a", model: "first"}

    for invalid <- [nil, %{slow: target}, %{safety: %{backend: "b"}}, %{capacity: target}] do
      assert_raise ArgumentError, fn ->
        Fallback.validate!(%{name: "policy", targets: [target], fallbacks: invalid})
      end
    end
  end
end
