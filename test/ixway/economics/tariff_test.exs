defmodule Ixway.Economics.TariffTest do
  use ExUnit.Case, async: true
  alias Ixway.Dialect.Anthropic
  alias Ixway.Economics.{Quotes, Tariff, Tariffs}
  alias Ixway.Operator.Settings

  def tariff do
    %{
      "currency" => "USD",
      "source" => "provider-test-v1",
      "coverage" => "request",
      "effective_from" => "2026-01-01T00:00:00Z",
      "components" => [
        component("input.short", "input", "2", %{"input_tokens_lte" => 200_000}),
        component("input.long", "input", "4", %{"input_tokens_gt" => 200_000}),
        component("output.short", "output", "12", %{"input_tokens_lte" => 200_000}),
        component("output.long", "output", "18", %{"input_tokens_gt" => 200_000}),
        component("read", "cache_read", "0.2", %{})
      ]
    }
  end

  def component(id, meter, rate, conditions),
    do: %{
      "id" => id,
      "meter" => meter,
      "rate" => rate,
      "per" => 1_000_000,
      "when" => conditions,
      "charge_scope" => "full_request"
    }

  def usage(n),
    do: %{
      "input_tokens" => n,
      "output_tokens" => 1000,
      "usage_complete" => true,
      "input_includes_cached" => true
    }

  test "the settings contract presents and casts route documents as JSON" do
    key = Tariffs.key(%{backend: "one", model: "model"})
    raw = %{key => tariff()}
    assert {:ok, parsed} = Settings.cast("pricing.tariffs", Jason.encode!(raw))
    assert parsed[key]["revision"]

    assert Enum.find(Settings.definitions(), &(&1.key == "pricing.tariffs")).type ==
             :json_object
  end

  test "extreme decimal exponents are rejected before arithmetic" do
    raw =
      Map.update!(tariff(), "components", fn [first | rest] ->
        [Map.put(first, "rate", "1e-999999999") | rest]
      end)

    assert {:error, _} = Tariff.normalize(raw)

    assert {:error, :cost_cap_exceeded} =
             Quotes.cap(
               %{"cost" => %{"kind" => "upper_bound", "amount" => "1"}},
               "1e999999999"
             )
  end

  test "boundary uses total prompt tokens and reprices input and output" do
    assert {:ok, t} = Tariff.normalize(tariff())
    assert Decimal.equal?(Tariff.cost(t, usage(200_000), %{}).cost_usd, "0.412")
    assert Decimal.equal?(Tariff.cost(t, usage(200_001), %{}).cost_usd, "0.818004")
    u = Map.put(usage(200_001), "cache_read_tokens", 100_000)
    assert Decimal.equal?(Tariff.cost(t, u, %{}).cost_usd, "0.438004")
  end

  test "custom tariffs cannot price only the message when sampling iterations are present" do
    {:ok, t} = Tariff.normalize(tariff())

    raw = %{
      "input_tokens" => 23_000,
      "output_tokens" => 1000,
      "iterations" => [
        %{"type" => "compaction", "input_tokens" => 180_000, "output_tokens" => 3500},
        %{"type" => "message", "input_tokens" => 23_000, "output_tokens" => 1000}
      ]
    }

    normalized = raw |> Anthropic.normalize_usage() |> Map.put("usage_complete", true)

    assert %{unpriced: true, cost_usd: nil, provenance: nil, row_ids: []} =
             result = Tariff.cost(t, normalized, %{})

    assert result.breakdown["reason"] == "sampling_iteration_tariff_unqualified"

    # A malformed normalized list must never fall through to message-only pricing.
    for invalid <- [nil, [], %{}, [nil]] do
      assert %{unpriced: true, cost_usd: nil} =
               Tariff.cost(t, Map.put(normalized, "billing_iterations", invalid), %{})
    end
  end

  test "incomplete billing evidence cannot produce a custom-tariff total" do
    {:ok, t} = Tariff.normalize(tariff())

    for iterations <- [nil, [], [%{"type" => "future"}]] do
      normalized =
        %{"input_tokens" => 23_000, "output_tokens" => 1000, "iterations" => iterations}
        |> Anthropic.normalize_usage()
        |> Map.put("usage_complete", true)

      assert normalized["billing_usage_complete"] == false
      assert %{unpriced: true, cost_usd: nil} = Tariff.cost(t, normalized, %{})
    end

    assert %{unpriced: true, cost_usd: nil} =
             Tariff.cost(t, Map.put(usage(1000), "billing_usage_complete", false), %{})
  end

  test "a compaction request cannot receive a single-iteration cost bound or complete estimate" do
    body = %{
      "messages" => [%{"role" => "user", "content" => "synthetic qualification"}],
      "context_management" => %{"edits" => [%{"type" => "compact_20260112"}]}
    }

    terms = Tariffs.terms(body)
    refute terms["request_coverage"]

    {:ok, t} =
      tariff()
      |> Map.put("bounds", %{"input_tokens" => 1000, "output_tokens" => 1000, "source" => "test"})
      |> Tariff.normalize()

    assert %{unpriced: true, cost_usd: nil} = Tariff.estimate(t, 100, 100, terms)
    assert {:error, :bound_unavailable} = Tariff.upper_bound(t, 100, terms)
  end

  test "ambiguous conditions, unsupported mode and incomplete usage cannot price" do
    {:ok, t} = Tariff.normalize(tariff())
    overlap = Map.update!(t, "components", &[component("overlap", "input", "1", %{}) | &1])
    assert %{unpriced: true, cost_usd: nil} = Tariff.cost(overlap, usage(200_001), %{})

    assert %{unpriced: true, cost_usd: nil} =
             Tariff.cost(t, Map.put(usage(200_001), "usage_complete", false), %{})

    only_batch =
      Map.update!(t, "components", &Enum.map(&1, fn c -> put_in(c, ["when", "api"], "batch") end))

    assert %{unpriced: true} = Tariff.cost(only_batch, usage(1000), %{"api" => "interactive"})
  end

  test "marginal input is charged by interval and cached allocation declines" do
    raw =
      tariff()
      |> Map.put("components", [
        %{
          component("a", "input", "2", %{"input_tokens_lte" => 200_000})
          | "charge_scope" => "marginal"
        },
        %{
          component("b", "input", "4", %{"input_tokens_gt" => 200_000})
          | "charge_scope" => "marginal"
        },
        component("o", "output", "12", %{})
      ])

    {:ok, t} = Tariff.normalize(raw)
    assert Decimal.equal?(Tariff.cost(t, usage(200_001), %{}).cost_usd, "0.412004")

    assert %{unpriced: true} =
             Tariff.cost(t, Map.put(usage(200_001), "cache_read_tokens", 1), %{})
  end

  test "incomplete non-token coverage retains lines but has no total" do
    {:ok, t} = tariff() |> Map.put("coverage", "tokens") |> Tariff.normalize()
    assert %{cost_usd: nil, unpriced: true, line_items: [_, _]} = Tariff.cost(t, usage(50), %{})
    assert {:error, :bound_unavailable} = Tariff.upper_bound(t, 100, %{})
  end

  test "unknown billing context cannot silently select an unconditional fallback rate" do
    raw =
      Map.update!(
        tariff(),
        "components",
        &[
          component("regional", "input", "8", %{"region" => "us", "api" => "interactive"}) | &1
        ]
      )

    {:ok, t} = Tariff.normalize(raw)

    assert %{unpriced: true, breakdown: %{"reason" => "billing_context_unknown"}} =
             Tariff.cost(t, usage(1000), %{"api" => "interactive"})

    # A known false condition excludes the component even if another is unknown.
    assert %{unpriced: false} = Tariff.cost(t, usage(1000), %{"api" => "batch"})
  end

  test "requested nonstandard processing is not evidence of the billed mode" do
    {:ok, t} = Tariff.normalize(tariff())
    base = %{"messages" => [%{"role" => "user", "content" => "Hello"}]}

    for body <- [
          Map.put(base, "service_tier", "auto"),
          Map.put(base, "service_tier", "flex"),
          Map.put(base, "service_tier", "priority"),
          Map.put(base, "speed", "fast")
        ] do
      terms = Tariffs.terms(body)
      assert terms["request_coverage"] == false
      assert %{unpriced: true, cost_usd: nil} = Tariff.cost(t, usage(1000), terms)
      assert {:error, :bound_unavailable} = Tariff.upper_bound(t, 100, terms)
    end
  end

  test "bounds require rates for all cache outcomes and the full input domain" do
    {:ok, t} =
      tariff()
      |> Map.put("bounds", %{
        "input_tokens" => 300_000,
        "output_tokens" => 1000,
        "source" => "enforced provider limits"
      })
      |> Tariff.normalize()

    assert {:error, :bound_unavailable} = Tariff.upper_bound(t, 1000, %{})

    extra =
      for meter <- ~w(cache_write cache_write_5m cache_write_1h),
          do: component(meter, meter, "5", %{})

    t = Map.update!(t, "components", &(&1 ++ extra))
    assert {:ok, bound} = Tariff.upper_bound(t, 1000, %{})
    assert Decimal.equal?(bound, "1.518")
    assert {:error, :bound_unavailable} = Tariff.upper_bound(t, nil, %{})
  end
end
