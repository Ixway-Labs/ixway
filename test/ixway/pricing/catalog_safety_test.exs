defmodule Ixway.Pricing.CatalogSafetyTest do
  use Ixway.DataCase, async: false
  alias Ixway.Pricing.{CatalogRates, PriceRow, Seeder, Table}

  @before ~U[2026-09-01 00:00:00Z]
  @reviewed ~U[2026-09-22 00:00:00Z]
  @fixture Path.expand("../../fixtures/pricing/llmdb_pr334.json", __DIR__)

  test "historical conditional catalog tariffs never become unconditional USD rows" do
    # ADR-0277 loads a Claude entry's standard request: its batch and US
    # residency multipliers are billed-mode conditions settlement guards, not
    # rates. Every other entry here is banded by length, period or plan.
    for model <- Jason.decode!(File.read!(@fixture))["models"],
        model["id"] != "claude-fable-5-1" do
      assert Seeder.model_rows(model) == [], model["id"]
    end

    fable =
      Enum.find(Jason.decode!(File.read!(@fixture))["models"], &(&1["id"] == "claude-fable-5-1"))

    rows = Map.new(Seeder.model_rows(fable), &{&1.usage_type, &1.usd_per_million})

    assert Map.keys(rows) |> Enum.sort() ==
             ~w(cache_read cache_write_1h cache_write_5m input output)

    assert Decimal.eq?(rows["cache_write_1h"], 20)
  end

  test "a derived rate needs its stated base, and a fee meter must be unambiguous" do
    input = %{id: "token.input", kind: "token", unit: "token", rate: 2, per: 1_000_000}
    output = %{id: "token.output", kind: "token", unit: "token", rate: 8, per: 1_000_000}

    derived = %{
      id: "token.cache_write.1h",
      kind: "token",
      unit: "token",
      meter: "cache_write_tokens",
      applies_when: %{"cache_ttl" => "1h"},
      derives_from: "token.input",
      multiplier: 2.0
    }

    search = %{
      id: "tool.web_search",
      kind: "tool",
      unit: "call",
      rate: 10,
      per: 1000,
      tool: "web_search"
    }

    batch = %{
      id: "pricing.batch",
      kind: "other",
      unit: "other",
      applies_to: ["token.*"],
      applies_when: %{"api" => "batch"},
      multiplier: 0.5
    }

    model = fn components -> %{id: "m", pricing: %{currency: "USD", components: components}} end

    assert {:ok, %{rates: rates}} =
             CatalogRates.standard(model.([input, output, derived, search, batch]))

    assert Decimal.eq?(rates["cache_write_1h"], 4)
    assert Decimal.eq?(rates["web_search"], 10_000)

    for {label, components} <- [
          missing_base: [output, derived],
          other_base: [input, output, %{derived | derives_from: "token.output"}],
          extra_condition: [
            input,
            output,
            %{derived | applies_when: %{"cache_ttl" => "1h", "api" => "batch"}}
          ],
          unknown_modifier: [input, output, %{batch | applies_when: %{"weather" => "rain"}}],
          banded_modifier: [
            input,
            output,
            %{batch | applies_when: %{"input_tokens" => %{"gt" => 1}}}
          ],
          scoped_modifier: [input, output, %{batch | applies_to: ["token.input"]}],
          two_searches: [input, output, search, %{search | id: "tool.web_search.2", rate: 25}]
        ] do
      assert {:error, _} = CatalogRates.standard(model.(components)), inspect(label)
      assert Seeder.model_rows(model.(components)) == [], inspect(label)
    end
  end

  test "API-equivalent token rates exclude explicit tool fees but refuse token conditions" do
    # Freeze the flat-plus-tool shape; current flagship catalog entries now
    # carry conditional metadata and must stay unknown to the flat reader.
    sol = %{
      pricing: %{
        currency: "USD",
        components: [
          %{id: "token.input", kind: "token", unit: "token", rate: 4, per: 1_000_000},
          %{id: "token.cache_read", kind: "token", unit: "token", rate: 0.4, per: 1_000_000},
          %{id: "token.cache_write", kind: "token", unit: "token", rate: 5, per: 1_000_000},
          %{id: "tool.search", kind: "tool", unit: "call", rate: 1, per: 1}
        ]
      }
    }

    assert {:ok, %{set_aside: [{:fee, "search"}]}} = CatalogRates.standard(sol)
    assert {:ok, rates} = CatalogRates.token_rates(sol)
    assert Decimal.eq?(rates["input"], Decimal.new("4"))
    assert Decimal.eq?(rates["cache_read"], Decimal.new("0.4"))
    assert Decimal.eq?(rates["cache_write"], Decimal.new("5"))
    assert {:ok, conditional_sol} = LLMDB.model(:openai, "gpt-5.6-sol")
    assert {:error, :unsupported_pricing_metadata} = CatalogRates.token_rates(conditional_sol)

    assert {:ok, astra} = LLMDB.model(:openai, "gpt-6-astra")
    assert {:error, :unsupported_pricing_metadata} = CatalogRates.token_rates(astra)

    conditional = %{
      pricing: %{
        currency: "USD",
        components: [
          %{
            id: "token.input",
            kind: "token",
            unit: "token",
            rate: 2,
            per: 1_000_000,
            applies_when: %{input_tokens: %{gt: 200_000}}
          }
        ]
      }
    }

    assert {:error, :conditional_rates} = CatalogRates.token_rates(conditional)

    modified_tool = %{
      pricing: %{
        currency: "USD",
        components: [
          %{id: "token.input", kind: "token", unit: "token", rate: 2},
          %{id: "tool.search", kind: "tool", unit: "call", rate: 1, applies_to: ["token.input"]}
        ]
      }
    }

    assert {:error, :unsupported_component} = CatalogRates.token_rates(modified_tool)
  end

  test "missing cache rates stay missing and explicit zero remains a rate" do
    model = %{id: "safe-flat", cost: %{input: 2.0, output: 0.0}}
    rows = Seeder.model_rows(model)
    assert Enum.map(rows, & &1.usage_type) |> Enum.sort() == ~w(input output)
    assert Decimal.equal?(Enum.find(rows, &(&1.usage_type == "output")).usd_per_million, 0)
  end

  test "conditional, malformed, excluded or non-USD components never fall back to cost" do
    component = %{id: "token.input", kind: "token", unit: "token", rate: 2, per: 1000}

    for changes <- [
          %{applies_when: %{input_tokens: %{gt: 200_000}}},
          %{excludes_when: %{api: "batch"}},
          %{multiplier: 0.5},
          %{derives_from: "token.output"},
          %{mode: "off_peak"},
          %{per: 0},
          %{per: -1},
          %{rate: -1},
          %{future_semantics: true}
        ] do
      model = %{
        id: "unsafe",
        cost: %{input: 99},
        pricing: %{currency: "USD", components: [Map.merge(component, changes)]}
      }

      assert Seeder.model_rows(model) == [], inspect(changes)
    end

    for pricing <- [
          %{currency: "credits", components: [component]},
          %{currency: "USD", components: [], excluded_cost_components: ["token.input"]},
          %{currency: "USD", components: [component, component]}
        ] do
      assert Seeder.model_rows(%{id: "unsafe", cost: %{input: 99}, pricing: pricing}) == []
    end
  end

  test "catalog reconciliation retires obsolete scoped and legacy rows, preserving overrides and history" do
    attrs = %{
      pattern: "retire-me",
      usage_type: "input",
      usd_per_million: "7",
      effective_from: @before,
      provenance: "catalog"
    }

    {:ok, _} =
      Table.put_rows([
        attrs,
        Map.put(attrs, :backend_id, "route-a"),
        Map.put(attrs, :backend_id, "route-b"),
        Map.merge(attrs, %{
          backend_id: "route-a",
          provenance: "negotiated",
          source_ref: "contract",
          usd_per_million: "3"
        })
      ])

    model = %{id: "retire-me", pricing: %{currency: "credits", components: []}}

    assert {:ok, preview} =
             Seeder.run(models: [{"route-a", model}], now: @reviewed, dry_run: true)

    assert preview.closed == 2
    assert Repo.aggregate(PriceRow, :count) == 4
    refute Repo.exists?(from r in PriceRow, where: not is_nil(r.effective_to))

    assert {:ok, result} = Seeder.run(models: [{"route-a", model}], now: @reviewed)
    assert result.closed == 2
    assert [%{model: "retire-me", reason: :unsupported_currency}] = result.skipped
    assert {:ok, %{provenance: "catalog"}} = Table.resolve("retire-me", "input", @before, nil)
    assert :unpriced = Table.resolve("retire-me", "input", @reviewed, nil)

    assert {:ok, %{provenance: "negotiated"}} =
             Table.resolve("retire-me", "input", @reviewed, "route-a")

    assert {:ok, %{provenance: "catalog"}} =
             Table.resolve("retire-me", "input", @reviewed, "route-b")

    assert {:ok, %{closed: 0, inserted: 0}} =
             Seeder.run(models: [{"route-a", model}], now: @reviewed)
  end

  test "disappearing cache meters and duplicate active rows are retired" do
    row = %{
      pattern: "flat-now",
      usage_type: "cache_write_1h",
      usd_per_million: "4",
      effective_from: @before,
      provenance: "catalog",
      backend_id: "route-a"
    }

    {:ok, _} = Table.put_rows([row, row])
    model = %{id: "flat-now", cost: %{input: 2, output: 4}}

    assert {:ok, %{closed: 2, inserted: 2}} =
             Seeder.run(models: [{"route-a", model}], now: @reviewed)

    assert :unpriced = Table.resolve("flat-now", "cache_write_1h", @reviewed, "route-a")
    assert {:ok, _} = Table.resolve("flat-now", "cache_write_1h", @before, "route-a")
  end

  test "a configured model removed from the catalog cannot inherit old flat prices" do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{id: "removed-route", provider: :groq, auth: :provider, models: ["removed-model"]}
      ],
      aliases: [],
      baseline: nil
    )

    Ixway.Gateway.Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Ixway.Gateway.Registry.reload()
    end)

    row = %{
      pattern: "removed-model",
      usage_type: "input",
      usd_per_million: "4",
      effective_from: @before,
      provenance: "catalog"
    }

    {:ok, _} = Table.put_rows([row, Map.put(row, :backend_id, "removed-route")])
    assert {:ok, %{closed: 2, inserted: 0}} = Seeder.run(now: @reviewed)
    assert :unpriced = Table.resolve("removed-model", "input", @reviewed, "removed-route")
    assert {:ok, _} = Table.resolve("removed-model", "input", @before, "removed-route")
  end

  test "provider collisions cannot choose an arbitrary unscoped tariff" do
    one = %{id: "collision", provider: "one", cost: %{input: 2, output: 4}}
    two = %{id: "collision", provider: "two", cost: %{input: 9, output: 12}}
    assert {:ok, result} = Seeder.run(models: [{nil, one}, {nil, two}], now: @reviewed)
    assert result.inserted == 0
    assert [%{reason: :ambiguous_catalog_model}] = result.skipped
    assert :unpriced = Table.resolve("collision", "input", @reviewed, nil)
  end
end
