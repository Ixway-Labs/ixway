defmodule Ixway.Observe.Routing.Escalation.CostsTest do
  use Ixway.DataCase, async: false

  alias Ixway.Observe.RequestRecord
  alias Ixway.Observe.Routing.Escalation.{Costs, Judgment, Report}
  alias Ixway.Pricing.Table

  @at ~U[2026-06-01 00:00:00.000000Z]
  @model "escalation-cost-fixture"

  test "known partial ledger sums stay separate from complete totals and missing reasons" do
    priced = request(%{cost_usd: Decimal.new("0.03"), cost_provenance: "catalog"})
    unpriced = request(%{resolved_model: "cost-fixture-without-rates"})
    partial = request(%{cost_usd: Decimal.new("0.01"), usage: %{"input_tokens" => 100}})
    on_prem = request(%{cost_breakdown: %{"utilization" => nil}})
    missing_usage = request(%{usage: nil, status: "upstream_error"})

    report = Costs.requests([priced, unpriced, partial, on_prem, missing_usage])

    assert Decimal.equal?(report.known_usd, "0.04")
    assert report.usd == nil
    assert report.recorded_priced == 2
    assert report.complete == 1
    assert report.rows == 5
    assert report.missing_reasons.missing_rate == 1
    assert report.missing_reasons.incomplete_usage == 1
    assert report.missing_reasons.accounting_inputs_unavailable == 1
    assert report.missing_reasons.missing_usage == 1
    assert report.statuses["upstream_error"] == 1

    assert Enum.find(report.requests, &(&1.request_id == partial.id)).observed.usd ==
             partial.cost_usd
  end

  test "a price-table row's evaluator breakdown is not an on-prem basis (ADR-0277)" do
    row =
      request(%{
        cost_usd: Decimal.new("0.03"),
        cost_provenance: "catalog",
        cost_breakdown: %{"pricing_version" => "ixway-token-tariff-4/x"}
      })

    report = Costs.requests([row])
    entry = Enum.find(report.requests, &(&1.request_id == row.id))
    assert entry.catalog_diagnostic != nil
    refute :accounting_inputs_unavailable in entry.missing_reasons
  end

  test "missing judge id and absent settlement are distinct, including pending and failed calls" do
    source = request(%{})

    calls = [
      %{request_id: source.id, judge_request_id: nil, verdict: "pending"},
      %{request_id: source.id, judge_request_id: Ecto.UUID.generate(), verdict: "error"}
    ]

    report = Costs.judges(calls, [source])
    assert report.rows == 2
    assert report.usd == nil
    assert report.missing_reasons == %{missing_judge_request_id: 1, missing_ledger_settlement: 1}
    assert report.verdicts == %{"pending" => 1, "error" => 1}
  end

  test "current catalog diagnostics never rewrite originally unpriced ledger costs" do
    seed_rates(@model, "1")
    recorded = request(%{})
    report = Costs.requests([recorded])
    [entry] = report.requests

    assert entry.observed.usd == nil
    assert report.usd == nil
    assert entry.missing_reasons == [:unpriced_recorded]
    assert entry.catalog_diagnostic.basis == :current_catalog_at_recorded_time
    assert Decimal.equal?(entry.catalog_diagnostic.usd, "0.0003")
    assert entry.catalog_diagnostic.at == @at
    assert Enum.all?(entry.catalog_diagnostic.rates, &(&1.source_ref == "test-contract"))

    assert Enum.all?(
             entry.catalog_diagnostic.rates,
             &(&1.effective_from == ~U[2026-01-01 00:00:00Z])
           )

    assert Repo.get!(RequestRecord, recorded.id).cost_usd == nil
  end

  test "recorded rates and on-prem accounting remain original provenance, not today's config" do
    seed_rates(@model, "1")
    costing = Ixway.Pricing.cost(@model, usage(), @at)

    recorded =
      request(%{
        cost_usd: costing.cost_usd,
        cost_provenance: "negotiated",
        cost_row_ids: costing.row_ids,
        cost_line_items:
          Enum.map(costing.line_items, fn item ->
            item
            |> Map.new(fn {key, value} -> {to_string(key), value} end)
            |> Map.update!("usd", &Decimal.to_string/1)
            |> Map.update!("usd_per_million", &Decimal.to_string/1)
          end)
      })

    local =
      request(%{
        cost_usd: Decimal.new("0.2"),
        cost_provenance: "amortized",
        cost_basis: "amortized_observed",
        usage: nil,
        cost_breakdown: %{"utilization" => 0.5, "duration_ms" => 500}
      })

    report = Costs.requests([recorded, local])
    assert report.complete == 2
    assert Decimal.equal?(report.usd, "0.2003")
    priced = Enum.find(report.requests, &(&1.request_id == recorded.id))
    assert priced.observed.provenance == "negotiated"
    assert length(priced.observed.rates) == 2
    assert priced.observed.rate_at == @at
    assert priced.observed.accounting_basis == "catalog_usage_computed"
    local_entry = Enum.find(report.requests, &(&1.request_id == local.id))
    assert local_entry.observed.accounting_basis == "amortized_observed"
    assert local_entry.catalog_diagnostic == nil
  end

  test "hypothetical fixed usage repricing includes all cache tiers once, never alternate task cost" do
    seed_rates("candidate-cost-fixture", "2")

    usage = %{
      "input_tokens" => 1_000,
      "output_tokens" => 100,
      "cache_read_tokens" => 400,
      "cache_write_5m_tokens" => 100,
      "cache_write_1h_tokens" => 50,
      "input_includes_cached" => true
    }

    recorded =
      request(%{usage: usage, cost_usd: Decimal.new("0.0011"), cost_provenance: "catalog"})

    result =
      Costs.hypothetical([recorded], %{model: "candidate-cost-fixture", backend_id: "cloud"})

    assert result.basis == :hypothetical_same_token_repricing
    assert result.actual_alternate_task_cost_usd == nil
    assert Decimal.equal?(result.candidate.usd, "0.0022")
    assert Decimal.equal?(result.incremental_usd, "0.0011")
    assert Costs.hypothetical([recorded], nil).incremental_usd == nil
  end

  test "cost groups distinguish keys sharing an asserted session and deduplicate request IDs" do
    # Nil and a real key are distinct owners; no mutable key config is needed.
    key =
      Repo.insert!(%Ixway.Gateway.Key{
        name: "cost group",
        key_hash: :crypto.strong_rand_bytes(32)
      })

    one = request(%{session_id: "shared", cost_usd: Decimal.new("1"), cost_provenance: "catalog"})

    two =
      request(%{
        session_id: "shared",
        virtual_key_id: key.id,
        cost_usd: Decimal.new("2"),
        cost_provenance: "catalog"
      })

    report = Costs.requests([one, two, one])
    assert report.rows == 2
    assert report.references == 3
    assert Decimal.equal?(report.usd, "3")
    assert length(report.sessions) == 2
  end

  test "report separates source-model totals from judges and preserves legacy judge_cost" do
    source = request(%{cost_usd: Decimal.new("0.7"), cost_provenance: "catalog"})
    judge = request(%{cost_usd: Decimal.new("0.1"), cost_provenance: "catalog"})

    Repo.insert!(%Judgment{
      request_id: source.id,
      session_id: source.session_id,
      intent: "ixway/cost-report",
      generation: "test",
      source: "offline",
      verdict: "error",
      judge_request_id: judge.id
    })

    report = Report.run("ixway/cost-report")
    assert report.judge_cost == %{rows: 1, priced: 1, unpriced: 0, usd: Decimal.new("0.1")}
    assert Decimal.equal?(report.cost_details.judges.usd, "0.1")
    assert Decimal.equal?(report.cost_details.source_models.usd, "0.7")
    assert report.cost_details.source_models.scope == :selected_source_requests_only
    assert report.cost_details.actual_isolated_run_spend_usd == nil
  end

  test "preflight exposes missing rates without assuming cloud accounting terms" do
    candidate = %{model: "cloud-without-rates", backend_id: "ollama-cloud"}
    preflight = Costs.preflight(candidate, @at)
    assert preflight.missing_rate_components == ["input", "output"]
    assert preflight.dollar_economics == :insufficient_evidence
    assert preflight.accounting_basis == :operator_verification_required
    seed_rates(@model, "1")
    priced = Costs.preflight(%{candidate | model: @model}, @at)
    assert priced.missing_rate_components == []
    assert priced.dollar_economics == :insufficient_evidence
    assert length(priced.rates) == 2
  end

  test "measured zero is a complete zero while unknown cache accounting is incomplete" do
    zero =
      request(%{usage: %{"input_tokens" => 0, "output_tokens" => 0}, cost_usd: Decimal.new(0)})

    assert Decimal.equal?(Costs.requests([zero]).usd, 0)

    cache =
      request(%{usage: Map.put(usage(), "cache_read_tokens", 10), cost_usd: Decimal.new("0.2")})

    report = Costs.requests([cache])
    assert report.usd == nil
    assert Decimal.equal?(report.known_usd, "0.2")
    assert report.missing_reasons == %{missing_cache_accounting_discriminator: 1}
  end

  test "a missing positive cache rate retains known diagnostic components, not a complete total" do
    model = "partial-cache-cost-fixture"

    assert {:ok, 2} =
             Table.put_rows(
               for component <- ~w(input output),
                   do: %{
                     pattern: model,
                     usage_type: component,
                     usd_per_million: Decimal.new(1),
                     provenance: "catalog",
                     effective_from: ~U[2026-01-01 00:00:00Z]
                   }
             )

    on_exit(fn -> Table.refresh() end)

    row =
      request(%{
        resolved_model: model,
        usage:
          Map.merge(usage(), %{
            "cache_read_tokens" => 10,
            "input_includes_cached" => false
          })
      })

    [entry] = Costs.requests([row]).requests
    assert entry.catalog_diagnostic.missing_rate_components == ["cache_read"]
    assert entry.catalog_diagnostic.usd == nil
    assert Decimal.equal?(entry.catalog_diagnostic.known_component_usd, "0.0003")
  end

  test "failed but priced judge references are charged once per ledger request" do
    source = request(%{})
    judge = request(%{status: "upstream_error", cost_usd: Decimal.new("0.1")})
    call = %{request_id: source.id, judge_request_id: judge.id, verdict: "error"}
    report = Costs.judges([call, call], [source])
    assert report.references == 2
    assert report.rows == 1
    assert Decimal.equal?(report.usd, "0.1")
    assert report.statuses == %{"upstream_error" => 1}
  end

  defp usage, do: %{"input_tokens" => 100, "output_tokens" => 200}

  defp request(attrs) do
    id = Ecto.UUID.generate()

    fields = %{
      id: id,
      session_id: Ecto.UUID.generate(),
      status: "ok",
      http_status: 200,
      ingress_dialect: "anthropic",
      requested_at: @at,
      completed_at: @at,
      inserted_at: @at,
      idempotency_key: :crypto.hash(:sha256, id),
      chain_id: id,
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, id),
      usage: usage(),
      resolved_model: @model,
      backend_id: "cloud"
    }

    Repo.insert!(struct!(RequestRecord, Map.merge(fields, attrs)))
  end

  defp seed_rates(model, amount) do
    rows =
      for type <- ~w(input output cache_read cache_write_5m cache_write_1h),
          do: %{
            pattern: model,
            usage_type: type,
            usd_per_million: Decimal.new(amount),
            provenance: "negotiated",
            source_ref: "test-contract",
            effective_from: ~U[2026-01-01 00:00:00Z]
          }

    assert {:ok, 5} = Table.put_rows(rows)
    on_exit(fn -> Table.refresh() end)
  end
end
