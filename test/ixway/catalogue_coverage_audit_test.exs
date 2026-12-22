defmodule Ixway.CatalogueCoverageAuditTest do
  # `mix ixway.audit`'s check of ADR-0277's partial contract against recorded
  # rows: a floor is never a total, and a refused billed mode says which.
  use Ixway.DataCase, async: false

  @floor %{
    "coverage" => "partial",
    "priced_usd" => "0.007",
    "unmetered" => ["web_search"],
    "reason" => "fee_unmetered"
  }

  test "well-formed partial and mode-unpriced rows are clean" do
    seed(cost_basis: "catalog_partial", cost_breakdown: @floor)

    seed(
      cost_basis: "catalog_mode_unpriced",
      cost_breakdown: %{"reason" => "inference_geo_us_unpriced"}
    )

    assert findings() == []
  end

  test "a partial row with a total, no floor or no unmetered fee is a finding" do
    seed(cost_basis: "catalog_partial", cost_breakdown: @floor, cost_usd: Decimal.new("0.01"))
    seed(cost_basis: "catalog_partial", cost_breakdown: Map.delete(@floor, "priced_usd"))
    seed(cost_basis: "catalog_partial", cost_breakdown: %{@floor | "unmetered" => []})
    seed(cost_basis: "catalog_mode_unpriced", cost_breakdown: %{})

    assert [partial, mode] = findings()
    assert partial =~ "3 catalog_partial request(s)"
    assert mode =~ "1 catalog_mode_unpriced request(s)"
  end

  defp findings do
    check = Enum.find(Ixway.Audit.checks(since: nil), &(&1.id == "catalogue-coverage-contract"))
    check.run.()
  end

  defp seed(opts) do
    id = Ecto.UUID.generate()

    row = %{
      id: Ecto.UUID.dump!(id),
      status: "ok",
      requested_at: DateTime.utc_now(),
      ingress_dialect: "anthropic",
      egress_path: "passthrough",
      stream: true,
      unpriced: true,
      usage: %{"input_tokens" => 1000, "output_tokens" => 500, "usage_complete" => true},
      idempotency_key: :crypto.hash(:sha256, id),
      chain_id: id,
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, id),
      inserted_at: DateTime.utc_now()
    }

    Repo.insert_all("gateway_requests", [Map.merge(row, Map.new(opts))])
  end
end
