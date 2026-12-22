defmodule Ixway.PricingTest do
  # The Pricing.Table ETS snapshot is global; every DB-backed test here
  # refreshes it from this test's sandboxed rows, so the module cannot be
  # async.
  use Ixway.DataCase, async: false

  alias Ixway.Pricing
  alias Ixway.Pricing.Table

  @model "pricing-test-model"
  @input_only_model "pricing-test-inputonly"
  @from ~U[2026-01-01 00:00:00Z]
  @at ~U[2026-06-01 00:00:00Z]

  describe "uncached_input/1" do
    test "provider input that excludes cached tokens is already the uncached count" do
      usage = %{"input_tokens" => 1000, "cache_read_tokens" => 400}

      assert Pricing.uncached_input(usage) == 1000
      assert Pricing.uncached_input(Map.put(usage, "input_includes_cached", false)) == 1000
    end

    test "provider input that includes cached tokens subtracts every cache tier" do
      usage = %{
        "input_tokens" => 1000,
        "cache_read_tokens" => 400,
        "cache_write_5m_tokens" => 100,
        "cache_write_1h_tokens" => 50,
        "input_includes_cached" => true
      }

      assert Pricing.uncached_input(usage) == 450
    end

    test "clamps at zero when cached tokens exceed the reported input" do
      usage = %{
        "input_tokens" => 100,
        "cache_read_tokens" => 400,
        "input_includes_cached" => true
      }

      assert Pricing.uncached_input(usage) == 0
    end

    test "unknown input stays unknown, never zero" do
      assert Pricing.uncached_input(%{"cache_read_tokens" => 400}) == nil
      assert Pricing.uncached_input(%{"input_tokens" => nil}) == nil
    end
  end

  describe "cost/4" do
    setup do
      seed_rows!([
        row(@model, "input", "3.00"),
        row(@model, "output", "15.00"),
        row(@model, "cache_read", "0.30"),
        row(@model, "cache_write", "3.75"),
        row(@model, "cache_write_5m", "3.75"),
        row(@model, "cache_write_1h", "6.00"),
        row(@input_only_model, "input", "1.00")
      ])

      :ok
    end

    test "prices input and output exactly" do
      usage = %{"input_tokens" => 1000, "output_tokens" => 2000}

      costing = Pricing.cost(@model, usage, @at)

      refute costing.unpriced
      # 1000 × 3.00/1M + 2000 × 15.00/1M = 0.003 + 0.030
      assert_usd(costing.cost_usd, "0.033")
      assert costing.provenance == "catalog"
      assert length(costing.row_ids) == 2

      assert_usd(line_item(costing, "input").usd, "0.003")
      assert line_item(costing, "input").tokens == 1000
      assert_usd(line_item(costing, "output").usd, "0.030")
      assert line_item(costing, "output").tokens == 2000
    end

    test "OpenAI cache writes use their own explicit catalog rate" do
      usage = %{
        "input_tokens" => 1_000,
        "output_tokens" => 0,
        "cache_read_tokens" => 200,
        "cache_write_tokens" => 300,
        "input_includes_cached" => true
      }

      costing = Pricing.cost(@model, usage, @at)

      refute costing.unpriced
      assert Pricing.uncached_input(usage) == 500
      assert_usd(line_item(costing, "cache_write").usd, "0.001125")
    end

    test "incomplete usage cannot produce a whole-request cost, even from zero counts" do
      for count <- [0, 1000] do
        usage = %{"input_tokens" => count, "output_tokens" => count, "usage_complete" => false}

        assert %{unpriced: true, cost_usd: nil, provenance: nil, row_ids: []} =
                 Pricing.cost(@model, usage, @at)
      end
    end

    test "incomplete usage still records the components whose counts were final" do
      # A cancelled stream: the prompt was sent and billed in full, and only
      # the output total never arrived. Refusing to *total* the request is
      # ADR-0109; refusing to *record* what the provider had already charged
      # for left that money out of every waste and reconciliation read.
      usage = %{
        "input_tokens" => 1000,
        "cache_read_tokens" => 400,
        "output_tokens" => nil,
        "usage_complete" => false
      }

      costing = Pricing.cost(@model, usage, @at)

      assert costing.unpriced
      assert costing.cost_usd == nil

      assert_usd(line_item(costing, "input").usd, "0.003")
      assert_usd(line_item(costing, "cache_read").usd, "0.00012")
      refute Enum.any?(costing.line_items, &(&1.usage_type == "output"))
    end

    test "an incomplete costing never claims price provenance for the whole request" do
      usage = %{"input_tokens" => 1000, "usage_complete" => false}

      costing = Pricing.cost(@model, usage, @at)

      # Line items carry their own per-row provenance; the request-level
      # fields stay empty so nothing downstream reads a partial as a total.
      assert costing.provenance == nil
      assert costing.row_ids == []
      assert line_item(costing, "input").provenance == "catalog"
    end

    test "explicitly complete zero usage remains a measured zero" do
      usage = %{"input_tokens" => 0, "output_tokens" => 0, "usage_complete" => true}
      assert %{unpriced: false, cost_usd: cost} = Pricing.cost(@model, usage, @at)
      assert_usd(cost, "0")
    end

    test "prices all five components" do
      usage = %{
        "input_tokens" => 1000,
        "output_tokens" => 1000,
        "cache_read_tokens" => 1000,
        "cache_write_5m_tokens" => 1000,
        "cache_write_1h_tokens" => 1000
      }

      costing = Pricing.cost(@model, usage, @at)

      refute costing.unpriced
      # 0.003 + 0.015 + 0.0003 + 0.00375 + 0.006
      assert_usd(costing.cost_usd, "0.02805")

      assert costing.line_items |> Enum.map(& &1.usage_type) |> Enum.sort() ==
               ["cache_read", "cache_write_1h", "cache_write_5m", "input", "output"]
    end

    test "input_includes_cached discriminator changes the billable input both ways" do
      base = %{"input_tokens" => 1000, "cache_read_tokens" => 400}

      # OpenAI-style: input already contains the 400 cached tokens.
      inclusive = Pricing.cost(@model, Map.put(base, "input_includes_cached", true), @at)
      assert line_item(inclusive, "input").tokens == 600
      # 600 × 3.00/1M + 400 × 0.30/1M = 0.0018 + 0.00012
      assert_usd(inclusive.cost_usd, "0.00192")

      # Anthropic-style: input excludes cached tokens and is billed as-is.
      exclusive = Pricing.cost(@model, Map.put(base, "input_includes_cached", false), @at)
      assert line_item(exclusive, "input").tokens == 1000
      # 1000 × 3.00/1M + 400 × 0.30/1M = 0.003 + 0.00012
      assert_usd(exclusive.cost_usd, "0.00312")
    end

    test "a positive component with no price row makes the whole costing UNPRICED" do
      usage = %{"input_tokens" => 1000, "output_tokens" => 500}

      costing = Pricing.cost(@input_only_model, usage, @at)

      assert costing.unpriced
      assert costing.cost_usd == nil
      assert costing.provenance == nil
      assert costing.row_ids == []
    end

    test "an entirely unknown model is UNPRICED, never $0" do
      costing = Pricing.cost("pricing-test-never-seeded", %{"input_tokens" => 10}, @at)

      assert costing.unpriced
      assert costing.cost_usd == nil
    end

    test "nil usage is UNPRICED with no line items" do
      costing = Pricing.cost(@model, nil, @at)

      assert costing.unpriced
      assert costing.cost_usd == nil
      assert costing.line_items == []
    end

    test "all-nil token counts mean unknown usage, not free usage" do
      usage = %{"input_tokens" => nil, "output_tokens" => nil, "cache_read_tokens" => nil}

      costing = Pricing.cost(@model, usage, @at)

      assert costing.unpriced
      assert costing.cost_usd == nil
    end

    test "known-zero usage prices to exactly $0 rather than UNPRICED" do
      usage = %{"input_tokens" => 0, "output_tokens" => 0, "cache_read_tokens" => 0}

      costing = Pricing.cost(@model, usage, @at)

      refute costing.unpriced
      assert_usd(costing.cost_usd, "0")
      assert costing.line_items == []
    end

    test "web searches price per call on the web_search meter (ADR-0277)" do
      seed_rows!([row(@model, "web_search", "10000")])
      usage = %{"input_tokens" => 1000, "output_tokens" => 0, "web_search_requests" => 3}

      costing = Pricing.cost(@model, usage, @at)

      refute costing.unpriced
      search = line_item(costing, "web_search")
      assert search.tokens == 3
      assert_usd(search.usd, "0.03")
      assert_usd(costing.cost_usd, "0.033")
    end

    test "a web search with no web_search rate leaves the request unpriced" do
      usage = %{"input_tokens" => 1000, "output_tokens" => 0, "web_search_requests" => 1}

      costing = Pricing.cost(@model, usage, @at)

      assert costing.unpriced
      assert costing.cost_usd == nil
    end

    test "prices at the requested point in time, not at the current rates" do
      seed_rows!([
        %{
          pattern: "pricing-test-dated",
          usage_type: "input",
          usd_per_million: Decimal.new("10.00"),
          effective_from: ~U[2025-01-01 00:00:00Z],
          effective_to: @from
        },
        row("pricing-test-dated", "input", "8.00")
      ])

      usage = %{"input_tokens" => 1_000_000}

      historical = Pricing.cost("pricing-test-dated", usage, ~U[2025-06-01 00:00:00Z])
      assert_usd(historical.cost_usd, "10.00")

      current = Pricing.cost("pricing-test-dated", usage, @at)
      assert_usd(current.cost_usd, "8.00")
    end
  end

  defp row(pattern, usage_type, rate) do
    %{
      pattern: pattern,
      usage_type: usage_type,
      usd_per_million: Decimal.new(rate),
      effective_from: @from
    }
  end

  # Table.put_rows/1 validates, inserts, and refreshes the ETS snapshot
  # within this test's sandbox.
  defp seed_rows!(rows) do
    {:ok, _count} = rows |> Enum.map(&Map.put_new(&1, :provenance, "catalog")) |> Table.put_rows()
    :ok
  end

  defp line_item(costing, usage_type) do
    Enum.find(costing.line_items, &(&1.usage_type == usage_type)) ||
      flunk("no #{usage_type} line item in #{inspect(costing.line_items)}")
  end

  defp assert_usd(%Decimal{} = actual, expected) do
    assert Decimal.compare(actual, Decimal.new(expected)) == :eq,
           "expected USD #{expected}, got #{actual}"
  end
end
