defmodule Ixway.Billing.StatementsTest do
  use Ixway.DataCase, async: false
  import Ixway.BillingFixtures
  alias Ixway.Billing.{Captured, Governance, Savings, Statements}
  alias Ixway.Economics.{Catalog, Tariffs}
  alias Ixway.Gateway.BillingPolicy
  setup :setup_authority

  test "a quarter nets all customer traffic and overhead, freezes approvals and flags late rows" do
    agreement = agreement()
    customer = settle()
    overhead = settle(role: "routing")
    assert {:ok, %{cost: cost}} = Captured.reproduce(customer)
    assert Decimal.equal?(cost, "3")
    assert overhead.request_class == "ixway_routing"
    route = Tariffs.key(%{backend: "billing-cloud", model: "economical"})
    params = statement_params(agreement, %{route => "6"})
    {:ok, report} = Statements.preview(agreement.scope_id, params, "user:owner")
    assert report["eligibility"] == "ready_for_approval", inspect(report)
    assert report["net_savings_usd"] == "24"
    assert report["share_usd"] == "6"
    # A statement an earlier release recorded verifies against the ledger.
    statement = statement(agreement, params)
    assert statement.body["report"]["share_usd"] == "6"
    assert Statements.present(statement, "user:owner")["reconciliation_status"] == "current"
    assert Statements.current?(statement, "user:owner")

    settle()

    assert Statements.present(statement, "user:owner")["reconciliation_status"] ==
             "requires_adjustment"

    # No adjustment can be made for it any more (ADR-0303); it stays as recorded.
    assert {:error, :retired_document_kind} =
             Governance.propose(
               agreement.scope_id,
               "adjustment",
               %{
                 "statement_id" => statement.id,
                 "amount_usd" => "-1.25",
                 "reason" => "reconciled refund",
                 "evidence_ref" => "provider:credit"
               },
               "user:owner"
             )

    assert {:error, :invalid_transition} =
             Governance.transition(
               agreement.scope_id,
               statement.id,
               "retire",
               statement.revision,
               "user:owner"
             )

    assert {:ok, same} = Governance.get(agreement.scope_id, statement.id, "user:owner")
    assert same.body == statement.body
  end

  test "a v5 ledger row qualifies, and an edited served field disqualifies it" do
    agreement = agreement()
    customer = settle()
    overhead = settle(role: "routing")
    assert customer.hash_version == 5 and overhead.hash_version == 5
    route = Tariffs.key(%{backend: "billing-cloud", model: "economical"})
    params = statement_params(agreement, %{route => "6"})
    {:ok, report} = Statements.preview(agreement.scope_id, params, "user:owner")
    assert report["eligibility"] == "ready_for_approval", inspect(report)

    Ixway.Repo.query!(
      "UPDATE gateway_requests SET served_model = 'not-what-answered' WHERE id = $1",
      [Ecto.UUID.dump!(customer.id)]
    )

    {:ok, report} = Statements.preview(agreement.scope_id, params, "user:owner")
    assert report["reasons"]["ledger_hash_unverified"] == 1, inspect(report)
  end

  test "negative savings participate before the quarterly floor" do
    agreement = agreement()
    settle()
    settle(model: "expensive")
    settle(role: "routing")

    routes = %{
      Tariffs.key(%{backend: "billing-cloud", model: "economical"}) => "6",
      Tariffs.key(%{backend: "billing-cloud", model: "expensive"}) => "60"
    }

    {:ok, report} =
      Statements.preview(agreement.scope_id, statement_params(agreement, routes), "user:owner")

    assert report["eligibility"] == "ready_for_approval", inspect(report)
    assert report["net_savings_usd"] == "-6"
    assert report["billable_savings_usd"] == "0"
  end

  # The Savings page follows the statement's order and names. Where the two
  # populations coincide — one closed quarter, every row priced and
  # qualified, nothing filtered — they must report the same three numbers.
  test "Savings and the statement give the same three figures for the same facts" do
    agreement = agreement()
    settle()
    settle(model: "expensive")
    settle(role: "routing")

    routes = %{
      Tariffs.key(%{backend: "billing-cloud", model: "economical"}) => "6",
      Tariffs.key(%{backend: "billing-cloud", model: "expensive"}) => "60"
    }

    params = statement_params(agreement, routes)
    {:ok, report} = Statements.preview(agreement.scope_id, params, "user:owner")
    assert report["eligibility"] == "ready_for_approval", inspect(report)

    {:ok, from, 0} = DateTime.from_iso8601(params["from"])
    {:ok, to, 0} = DateTime.from_iso8601(params["to"])
    savings = Savings.statement(from, to)

    saved =
      Decimal.sub(
        Decimal.new(report["baseline_priced_subtotal_usd"]),
        Decimal.new(report["actual_priced_subtotal_usd"])
      )

    # Saved −$3 (27 − 30), net of $3 gateway use −$6, after the floor $0.
    assert Decimal.equal?(savings.gross_saving_usd, saved)
    assert Decimal.equal?(savings.gross_saving_usd, "-3")
    assert Decimal.equal?(savings.ixway_consumed.cost_usd, report["overhead_priced_subtotal_usd"])
    assert Decimal.equal?(savings.net_saving_usd, report["net_savings_usd"])
    assert Decimal.equal?(savings.net_saving_usd, "-6")
    assert Decimal.equal?(savings.billable_saving_usd, report["billable_savings_usd"])
    assert Decimal.equal?(savings.billable_saving_usd, "0")
  end

  test "unknown overhead blocks a fee even with known customer savings" do
    agreement = agreement()
    settle()
    settle(role: "routing", usage: %{"input_tokens" => 4, "usage_complete" => false})

    {:ok, report} =
      Statements.preview(agreement.scope_id, statement_params(agreement), "user:owner")

    assert report["eligibility"] == "provisional"
    assert report["reasons"]["unqualified_pricing"] == 1, inspect(report)
    assert report["share_usd"] == nil

    assert {:error, :retired_document_kind} =
             Governance.propose(
               agreement.scope_id,
               "statement",
               statement_params(agreement),
               "user:owner"
             )
  end

  test "missing reconciliation, ambiguous attempts and old hash versions cannot qualify" do
    agreement = agreement()

    row =
      settle(
        attempts: [
          %{target: %{backend: "billing-cloud", model: "economical"}, outcome: :ok},
          %{target: %{backend: "billing-cloud", model: "economical"}, outcome: :ok}
        ]
      )

    {:ok, report} =
      Statements.preview(agreement.scope_id, statement_params(agreement), "user:owner")

    assert report["reasons"]["attempt_costs_unresolved"] == 1, inspect(report)
    assert report["reasons"]["reconciliation_or_quality_evidence_missing"] == nil
    assert report["share_usd"] == nil

    assert {:error, :unqualified_pricing} =
             Captured.reproduce(%{row | request_class: "ixway_extraction"})

    assert BillingPolicy.agreement(agreement.scope_id)
  end

  test "shared conditional baseline pricing uses the captured document across a threshold" do
    scope = BillingPolicy.scope(nil)
    {:ok, model} = LLMDB.model(:openai, "gpt-6-sol")

    {:ok, proposal} =
      Catalog.propose(model, %{
        "source" => "reviewed:upstream",
        "effective_from" => "2020-01-01T00:00:00Z",
        "coverage" => "request"
      })

    shared =
      Map.put(proposal, "pricing_context", %{
        "api" => "responses",
        "service_tier" => "default",
        "regional_processing" => false
      })

    baseline =
      activate(scope, "tariff", %{
        "route" => %{"backend" => "billing-cloud", "model" => "baseline"},
        "tariff" => shared
      })

    actual = activate(scope, "tariff", tariff("1"))

    agreement =
      agreement(scope, baseline, [actual], %{
        "contract_ref" => "contract:conditional",
        "attribution_ref" => "costs:all"
      })

    usage = %{
      "input_tokens" => 272_001,
      "output_tokens" => 100_000,
      "input_includes_cached" => true,
      "usage_complete" => true,
      "cache_read_tokens" => 20_000,
      "cache_write_tokens" => 10_000
    }

    # Actual cache rates are deliberately undeclared: baseline remains computable,
    # while the complete request cannot qualify for a savings fee.
    row = settle(usage: usage)
    assert Decimal.equal?(row.baseline_cost_usd, "2.526004")
    assert row.cost_usd == nil
    activate(scope, "tariff", tariff("99", "baseline"))

    assert get_in(row.counterfactual, ["inputs", "billing", "agreement", "revision"]) ==
             agreement.revision

    assert {:error, :unqualified_pricing} = Captured.reproduce(row)
  end

  test "native unary usage receives the same completion evidence for actual and baseline pricing" do
    agreement()

    row =
      settle(
        usage: nil,
        dialect: :openai_chat,
        response_body:
          Jason.encode!(%{
            "choices" => [%{"message" => %{"role" => "assistant", "content" => "ok"}}],
            "usage" => %{
              "prompt_tokens" => 1_000_000,
              "completion_tokens" => 0,
              "prompt_tokens_details" => %{"cached_tokens" => 0}
            }
          })
      )

    assert row.usage["usage_complete"] == true
    assert {:ok, %{saving: saving}} = Captured.reproduce(row)
    assert Decimal.equal?(saving, "27")
  end
end
