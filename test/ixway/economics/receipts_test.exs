defmodule Ixway.Economics.ReceiptsTest do
  use ExUnit.Case, async: true
  alias Ixway.Economics.Receipts
  alias Ixway.Observe.RequestRecord

  test "a priced final attempt cannot hide an earlier possibly billed attempt" do
    row = %RequestRecord{
      id: Ecto.UUID.generate(),
      cost_usd: Decimal.new("0.01"),
      unpriced: false,
      usage: %{"input_tokens" => 10, "output_tokens" => 10, "usage_complete" => true},
      routing_decision: %{
        "attempts" => [
          %{"outcome" => %{"kind" => "upstream_status", "status" => 502}},
          %{"outcome" => %{"kind" => "relayed"}}
        ]
      }
    }

    assert %{
             "cost" => %{
               "state" => "unknown",
               "amount" => nil,
               "coverage" => "final_attempt_only"
             }
           } = Receipts.present(row)

    row =
      put_in(row.routing_decision["attempts"], [
        %{"outcome" => %{"kind" => "capacity"}},
        %{"outcome" => %{"kind" => "relayed"}}
      ])

    assert %{"cost" => %{"state" => "known"}} = Receipts.present(row)
  end

  describe "catalogue coverage (ADR-0277)" do
    defp catalogue_row(basis, breakdown) do
      %RequestRecord{
        id: Ecto.UUID.generate(),
        cost_usd: nil,
        unpriced: true,
        cost_basis: basis,
        cost_breakdown: breakdown,
        usage: %{"input_tokens" => 1000, "output_tokens" => 500, "usage_complete" => true}
      }
    end

    test "a partial row reports its floor, never as a known total" do
      row =
        catalogue_row("catalog_partial", %{
          "coverage" => "partial",
          "priced_usd" => "0.007",
          "unmetered" => ["web_search"],
          "reason" => "fee_unmetered",
          "pricing_version" => "v"
        })

      assert %{
               "cost" => %{
                 "state" => "partial",
                 "amount" => "0.007",
                 "coverage" => "tokens_and_metered_fees",
                 "reason" => "fee_unmetered",
                 "details" => %{"unmetered" => ["web_search"]}
               }
             } = Receipts.present(row)
    end

    test "a partial row behind an earlier billed attempt is unknown" do
      row = %{
        catalogue_row("catalog_partial", %{"priced_usd" => "0.007", "reason" => "fee_unmetered"})
        | routing_decision: %{
            "attempts" => [
              %{"outcome" => %{"kind" => "upstream_status", "status" => 502}},
              %{"outcome" => %{"kind" => "relayed"}}
            ]
          }
      }

      assert %{"cost" => %{"state" => "unknown", "amount" => nil}} = Receipts.present(row)
    end

    test "a nonstandard billed mode is unknown, with the mode as its reason" do
      row =
        catalogue_row("catalog_mode_unpriced", %{
          "reason" => "inference_geo_us_unpriced",
          "pricing_version" => "v"
        })

      assert %{
               "cost" => %{
                 "state" => "unknown",
                 "amount" => nil,
                 "reason" => "inference_geo_us_unpriced"
               }
             } = Receipts.present(row)
    end
  end

  test "incomplete usage cannot expose a total even on a legacy priced row" do
    row = %RequestRecord{
      id: Ecto.UUID.generate(),
      cost_usd: Decimal.new("0.01"),
      unpriced: false,
      usage: %{"input_tokens" => 10, "output_tokens" => nil, "usage_complete" => false}
    }

    assert %{"cost" => %{"amount" => nil, "reason" => "incomplete_usage"}} = Receipts.present(row)
  end

  test "subscription comparison refuses incomplete and earlier-attempt usage" do
    row = %RequestRecord{
      cost_basis: "subscription_unallocated",
      status: "ok",
      interrupted: false,
      usage: %{"input_tokens" => 10, "output_tokens" => nil},
      input_includes_cached: true
    }

    assert %{
             "cost" => %{"state" => "unknown", "amount" => nil},
             "api_equivalent" => %{
               "state" => "unknown",
               "amount" => nil,
               "reason" => "incomplete_usage"
             }
           } = Receipts.present(row)

    row = %{
      row
      | usage: %{"input_tokens" => 10, "output_tokens" => 10},
        routing_decision: %{
          "attempts" => [
            %{"outcome" => %{"kind" => "upstream_status", "status" => 502}},
            %{"outcome" => %{"kind" => "relayed"}}
          ]
        }
    }

    assert %{
             "api_equivalent" => %{
               "state" => "unknown",
               "amount" => nil,
               "reason" => "earlier_attempt_usage_unknown"
             }
           } = Receipts.present(row)
  end

  test "a legacy subscription dollar value cannot become a billed receipt amount" do
    row = %RequestRecord{
      cost_basis: "subscription_unallocated",
      cost_usd: Decimal.new("0"),
      unpriced: false,
      status: "ok",
      interrupted: false,
      usage: %{"input_tokens" => 10, "output_tokens" => 10},
      input_includes_cached: false
    }

    assert %{
             "cost" => %{
               "state" => "unknown",
               "amount" => nil,
               "reason" => "subscription_unallocated"
             }
           } = Receipts.present(row)
  end

  describe "pricing policy outcomes (ADR-0300)" do
    defp policy_row(basis, cost, traffic) do
      %RequestRecord{
        id: Ecto.UUID.generate(),
        cost_basis: basis,
        cost_provenance: basis,
        cost_usd: Decimal.new(cost),
        unpriced: false,
        status: "ok",
        interrupted: false,
        usage: %{"input_tokens" => 10, "output_tokens" => 10, "usage_complete" => true},
        input_includes_cached: false,
        cost_breakdown: %{"undeclared_price" => %{"traffic" => traffic}}
      }
    end

    test "an estimate is reported as estimated, never as a known cost" do
      receipt = Receipts.present(policy_row("estimated_api_equivalent", "0.03", "subscription"))

      assert %{
               "cost" => %{
                 "state" => "estimated",
                 "amount" => "0.03",
                 "basis" => "estimated_api_equivalent",
                 "invoice_verified" => false
               }
             } = receipt

      # The cost already is the comparison; a second one would repeat it.
      refute Map.has_key?(receipt, "api_equivalent")
    end

    test "a subscription $0 by policy keeps its read-time API comparison" do
      receipt = Receipts.present(policy_row("policy_zero", "0", "subscription"))

      assert %{"cost" => %{"state" => "known", "amount" => "0", "basis" => "policy_zero"}} =
               receipt

      assert %{"api_equivalent" => %{"billed" => false}} = receipt
    end

    test "a local $0 by policy carries no subscription comparison" do
      refute Map.has_key?(
               Receipts.present(policy_row("policy_zero", "0", "local")),
               "api_equivalent"
             )
    end
  end
end
