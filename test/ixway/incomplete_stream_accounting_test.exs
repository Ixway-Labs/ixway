defmodule Ixway.IncompleteStreamAccountingTest do
  use Ixway.DataCase, async: false

  test "the audit flags priced incomplete usage, including a zero cost" do
    seed(%{"usage_complete" => false}, cost_usd: Decimal.new(0), unpriced: false)
    seed(%{"usage_complete" => false}, cost_usd: Decimal.new("0.12"), unpriced: true)
    assert [finding] = findings()
    assert finding =~ "2 request(s) price incomplete stream usage"
  end

  test "unknown token cost, complete zero usage and time-based hardware cost are valid" do
    seed(%{"usage_complete" => false}, cost_usd: nil, unpriced: true)

    seed(%{"usage_complete" => true, "input_tokens" => 0, "output_tokens" => 0},
      cost_usd: Decimal.new(0)
    )

    seed(%{"usage_complete" => false},
      cost_usd: Decimal.new("0.01"),
      cost_basis: "amortized_observed"
    )

    assert findings() == []
  end

  test "legacy interrupted zeros lack evidence; final counts and non-stream zeros are not flagged" do
    zero = %{"input_tokens" => 0, "output_tokens" => 0}
    seed(zero, cost_usd: Decimal.new(0), interrupted: true)
    seed(zero, cost_usd: Decimal.new(0), interrupted: false)
    seed(zero, cost_usd: Decimal.new(0), interrupted: true, stream: false)
    seed(Map.put(zero, "usage_complete", true), cost_usd: Decimal.new(0), interrupted: true)
    assert [{:unverifiable, finding}] = findings()
    assert finding =~ "1 legacy interrupted Anthropic stream(s)"
    assert findings(DateTime.add(DateTime.utc_now(), 60, :second)) == []
  end

  defp findings(since \\ nil) do
    check =
      Enum.find(Ixway.Audit.checks(since: since), &(&1.id == "incomplete-stream-accounting"))

    check.run.()
  end

  defp seed(usage, opts) do
    id = Ecto.UUID.generate()

    row = %{
      id: Ecto.UUID.dump!(id),
      status: "client_cancelled",
      requested_at: DateTime.utc_now(),
      ingress_dialect: "anthropic",
      egress_path: "passthrough",
      stream: true,
      usage: usage,
      idempotency_key: :crypto.hash(:sha256, id),
      chain_id: id,
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, id),
      inserted_at: DateTime.utc_now()
    }

    Repo.insert_all("gateway_requests", [Map.merge(row, Map.new(opts))])
  end
end
