defmodule Ixway.Pricing.CounterfactualTest do
  # Re-pricing goes through the global Pricing.Table ETS snapshot, so the
  # module cannot be async.
  use Ixway.DataCase, async: false

  alias Ixway.Pricing.Counterfactual
  alias Ixway.Pricing.Seeder
  alias Ixway.Pricing.Table

  @from ~U[2026-01-01 00:00:00Z]
  @at ~U[2026-06-01 00:00:00Z]

  describe "compute/4" do
    test "no declared baseline means no counterfactual, never a guessed one" do
      usage = %{"input_tokens" => 1000}

      assert Counterfactual.compute(nil, usage, Decimal.new("0.01"), @at) == nil
    end

    test "a baseline declared after the request records nothing" do
      baseline = %{model: "cf-baseline-model", effective_from: ~U[2026-07-01 00:00:00Z]}
      usage = %{"input_tokens" => 1000}

      assert Counterfactual.compute(baseline, usage, Decimal.new("0.01"), @at) == nil
    end

    test "an unpriced baseline records the attempt with nil cost and nil saving" do
      # Flush stale snapshot state: this test relies on the baseline model
      # having no rows at all.
      :ok = Table.refresh()

      baseline = %{model: "cf-unpriced-baseline", effective_from: @from}
      usage = %{"input_tokens" => 1000}

      result = Counterfactual.compute(baseline, usage, Decimal.new("0.5"), @at)

      assert result.baseline_model == "cf-unpriced-baseline"
      assert result.baseline_cost_usd == nil
      assert result.saving_usd == nil
      assert result.unpriced == true
      assert result.methodology_version == 3
      assert result.inputs["usage"] == usage
      assert result.inputs["at"] == DateTime.to_iso8601(@at)
      assert result.inputs["baseline_row_ids"] == []
    end

    test "unknown usage yields an unpriced counterfactual, not baseline = $0" do
      baseline = %{model: "cf-baseline-model"}

      result = Counterfactual.compute(baseline, nil, Decimal.new("0.5"), @at)

      assert result.unpriced == true
      assert result.baseline_cost_usd == nil
      assert result.saving_usd == nil
      assert result.inputs["line_items"] == []
    end

    test "a partially priced baseline stays unpriced but keeps its priced line items" do
      seed_rows!([row("cf-partial-baseline", "input", "10.00")])

      baseline = %{model: "cf-partial-baseline", effective_from: @from}
      usage = %{"input_tokens" => 1000, "output_tokens" => 500}

      result = Counterfactual.compute(baseline, usage, Decimal.new("0.5"), @at)

      assert result.unpriced == true
      assert result.baseline_cost_usd == nil
      assert result.saving_usd == nil

      assert result.inputs["line_items"] == [
               %{"usage_type" => "input", "tokens" => 1000, "usd_per_million" => "10.00"}
             ]
    end

    test "re-prices actual usage at baseline rates and records the saving" do
      seed_rows!([
        row("cf-priced-baseline", "input", "10.00"),
        row("cf-priced-baseline", "output", "30.00")
      ])

      baseline = %{model: "cf-priced-baseline", effective_from: @from}
      usage = %{"input_tokens" => 1000, "output_tokens" => 1000}

      result = Counterfactual.compute(baseline, usage, Decimal.new("0.01"), @at)

      refute result.unpriced
      assert result.baseline_model == "cf-priced-baseline"
      assert result.methodology_version == 3

      # 1000 × 10.00/1M + 1000 × 30.00/1M = 0.04
      assert Decimal.compare(result.baseline_cost_usd, Decimal.new("0.04")) == :eq
      # saving = baseline 0.04 − actual 0.01
      assert Decimal.compare(result.saving_usd, Decimal.new("0.03")) == :eq

      # The result carries its inputs so history can be re-derived.
      assert result.inputs["usage"] == usage
      assert result.inputs["at"] == DateTime.to_iso8601(@at)

      assert [id_a, id_b] = result.inputs["baseline_row_ids"]
      assert {:ok, _} = Ecto.UUID.cast(id_a)
      assert {:ok, _} = Ecto.UUID.cast(id_b)

      assert result.inputs["line_items"] == [
               %{"usage_type" => "input", "tokens" => 1000, "usd_per_million" => "10.00"},
               %{"usage_type" => "output", "tokens" => 1000, "usd_per_million" => "30.00"}
             ]
    end
  end

  # Regression: Refresh
  # provider pricing writes only provider-scoped rows and closes the unscoped
  # catalogue rows for every model a backend serves, so a baseline that names
  # only a model reads nothing.
  describe "on an installation that has run Refresh provider pricing" do
    setup do
      seed_rows!([row("cf-refreshed", "input", "9.00"), row("cf-refreshed", "output", "9.00")])

      {:ok, _summary} =
        Seeder.run(
          models: [{"cf-provider", %{id: "cf-refreshed", cost: %{input: 3.0, output: 15.0}}}],
          now: ~U[2026-02-01 00:00:00Z]
        )

      :ok
    end

    test "a baseline that names only a model is unpriced" do
      usage = %{"input_tokens" => 1000, "output_tokens" => 1000}
      baseline = %{model: "cf-refreshed", effective_from: @from}

      result = Counterfactual.compute(baseline, usage, Decimal.new("0.001"), @at)

      assert result.unpriced
      assert result.baseline_cost_usd == nil
      assert result.inputs["baseline_row_ids"] == []
    end

    test "a baseline that names its provider is priced at that provider's rates" do
      usage = %{"input_tokens" => 1000, "output_tokens" => 1000}
      baseline = %{model: "cf-refreshed", backend: "cf-provider", effective_from: @from}

      result = Counterfactual.compute(baseline, usage, Decimal.new("0.001"), @at)

      refute result.unpriced
      # 1000 × 3.00/1M + 1000 × 15.00/1M
      assert Decimal.equal?(result.baseline_cost_usd, Decimal.new("0.018"))
      assert Decimal.equal?(result.saving_usd, Decimal.new("0.017"))
      assert result.methodology_version == 3
      assert result.inputs["baseline_backend"] == "cf-provider"
    end
  end

  defp row(pattern, usage_type, rate) do
    %{
      pattern: pattern,
      usage_type: usage_type,
      usd_per_million: Decimal.new(rate),
      effective_from: @from,
      provenance: "catalog"
    }
  end

  defp seed_rows!(rows) do
    {:ok, _count} = Table.put_rows(rows)
    :ok
  end
end
