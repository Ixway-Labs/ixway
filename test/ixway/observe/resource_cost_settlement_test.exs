defmodule Ixway.Observe.ResourceCostSettlementTest do
  use Ixway.DataCase, async: false
  alias Ixway.Economics.{Tariff, Tariffs}
  alias Ixway.Gateway.{Registry, RoutingDecision, Utilization}
  alias Ixway.Observe.{Envelope, Settlement}
  alias Ixway.Pricing.Table

  @hardware %{
    idle_watts: 10,
    peak_watts: 100,
    usd_per_kwh: 0.20,
    capital_usd: 2_000,
    amortization_months: 36
  }

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    Table.refresh()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      Utilization.reset()
    end)

    :ok
  end

  defp configure(extra) do
    # Independent pricing fixtures, rather than a live resource identity edit.
    Registry.delete_backend("cost-local")

    backend =
      Map.merge(
        %{
          id: "cost-local",
          engine: :ollama,
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          models: ["local-model"],
          cost_model: @hardware
        },
        extra
      )

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [backend],
      aliases: [],
      intents: [],
      baseline: nil
    )

    Registry.reload()
    Utilization.put_window("cost-local", 600_000, 300_000)
  end

  defp envelope do
    first = DateTime.utc_now()

    %Envelope{
      ingress_dialect: :openai_chat,
      method: "POST",
      path: "/v1/chat/completions",
      requested_at: first,
      upstream_started_at: first,
      completed_at: DateTime.add(first, 1_000, :millisecond),
      status: :ok,
      http_status: 200,
      requested_model: "local-model",
      resolved_model: "local-model",
      backend_id: "cost-local",
      request_body: ~s({"model":"local-model","messages":[]}),
      response_body: "{}",
      egress_path: :req_llm,
      usage_override: %{"input_tokens" => 2, "output_tokens" => 3}
    }
  end

  defp interval(envelope, overrides \\ %{}) do
    Map.merge(
      %{
        backend_id: envelope.backend_id,
        resource_key: envelope.backend_id,
        cost_model: @hardware,
        ledger_basis_complete: true,
        upstream_started_at: DateTime.to_iso8601(envelope.upstream_started_at),
        completed_at: DateTime.to_iso8601(envelope.completed_at)
      },
      overrides
    )
  end

  defp with_evidence(envelope, intervals, overrides \\ %{}) do
    evidence = Map.merge(%{version: 1, complete: true, intervals: intervals}, overrides)

    %{
      envelope
      | routing_decision: %RoutingDecision{feature_values: %{local_resource_usage: evidence}}
    }
  end

  defp assert_incomplete(envelope) do
    settlement = Settlement.prepare(envelope)
    assert settlement.fields.unpriced
    assert settlement.fields.cost_usd == nil
    assert settlement.fields.cost_breakdown["allocation_status"] == "incomplete_resource_basis"
    settlement
  end

  defp token_model,
    do: "resource-token-#{System.unique_integer([:positive])}"

  defp with_model(envelope, model),
    do: %{envelope | requested_model: model, resolved_model: model}

  defp seed_token_prices(model) do
    {:ok, 2} =
      Table.put_rows(
        for {usage_type, rate} <- [{"input", "2"}, {"output", "12"}] do
          %{
            pattern: model,
            backend_id: "cost-local",
            usage_type: usage_type,
            usd_per_million: rate,
            effective_from: ~U[2026-01-01 00:00:00Z],
            provenance: "override",
            source_ref: "resource-cost-token-authority"
          }
        end
      )
  end

  test "the local token policy is captured at dispatch and explicit token rates take precedence" do
    configure(%{cost_model: nil})
    model = token_model()
    request = with_model(envelope(), model)
    attempt = interval(request, %{cost_model: nil, local_token_default: true})
    request = with_evidence(request, [attempt])
    fields = Settlement.prepare(request).fields
    # The default local pricing policy: $0.00 by policy (ADR-0300).
    assert Decimal.equal?(fields.cost_usd, 0)
    assert fields.cost_provenance == "policy_zero"
    assert fields.cost_row_ids == []

    assert Settlement.prepare(%{request | usage_override: %{"usage_complete" => false}}).fields.unpriced

    seed_token_prices(model)
    assert Decimal.positive?(Settlement.prepare(request).fields.cost_usd)
  end

  defp with_token_tariff(envelope, intervals) do
    {:ok, tariff} =
      Tariff.normalize(%{
        "currency" => "USD",
        "source" => "test-token-tariff",
        "coverage" => "request",
        "effective_from" => "2026-01-01T00:00:00Z",
        "components" =>
          for {meter, rate} <- [{"input", "2"}, {"output", "12"}] do
            %{
              "id" => meter,
              "meter" => meter,
              "rate" => rate,
              "per" => 1_000_000,
              "when" => %{},
              "charge_scope" => "full_request"
            }
          end
      })

    tariff_key = Tariffs.key(%{backend: envelope.backend_id, model: envelope.resolved_model})

    envelope
    |> with_evidence(intervals)
    |> Map.update!(:routing_decision, fn decision ->
      features =
        Map.put(decision.feature_values, :economics, %{
          "terms" => %{},
          "tariffs" => %{tariff_key => tariff}
        })

      %{decision | feature_values: features}
    end)
    |> Map.update!(:usage_override, &Map.put(&1, "usage_complete", true))
  end

  test "shared and known-parallel resources settle UNPRICED with an explicit incomplete basis" do
    for extra <- [%{resource_group: "gpu-0"}, %{max_parallel: 2}] do
      configure(extra)
      settlement = Settlement.prepare(envelope())
      assert settlement.fields.unpriced
      assert settlement.fields.cost_usd == nil
      assert settlement.fields.cost_breakdown["allocation_status"] == "incomplete_resource_basis"
      assert settlement.fields.cost_breakdown["source"] == "declared_power_estimate"
    end
  end

  test "the legacy serialized estimate remains available and discloses its source" do
    configure(%{max_parallel: 1})
    settlement = Settlement.prepare(envelope())
    refute settlement.fields.unpriced
    assert %Decimal{} = settlement.fields.cost_usd
    assert settlement.fields.cost_basis == "amortized_observed"
    assert settlement.fields.cost_breakdown["source"] == "declared_power_estimate"
    assert settlement.fields.cost_breakdown["physical_utilization"] == nil
  end

  test "immutable serialized evidence accepts both atom and JSON keys" do
    configure(%{max_parallel: 1})
    envelope = envelope()
    evidence = with_evidence(envelope, [interval(envelope)])

    features = evidence.routing_decision.feature_values

    for values <- [features, Jason.decode!(Jason.encode!(features))] do
      decision = %{evidence.routing_decision | feature_values: values}
      settlement = Settlement.prepare(%{evidence | routing_decision: decision})
      refute settlement.fields.unpriced
      assert %Decimal{} = settlement.fields.cost_usd
      assert settlement.fields.cost_basis == "amortized_observed"
    end
  end

  test "editing a budget during a request cannot reprice its immutable local attempt" do
    configure(%{max_parallel: 1})
    envelope = envelope()
    evidence = with_evidence(envelope, [interval(envelope)])
    configure(%{max_parallel: 1, cost_model: %{@hardware | capital_usd: 20_000}})
    assert_incomplete(evidence)
  end

  test "resource reassignment and parallel to serialized edits cannot activate legacy pricing" do
    configure(%{max_parallel: 1})
    envelope = envelope()

    for overrides <- [
          %{resource_key: "resource:old-gpu", ledger_basis_complete: false},
          %{ledger_basis_complete: false}
        ] do
      assert_incomplete(with_evidence(envelope, [interval(envelope, overrides)]))
    end

    configure(%{max_parallel: 1, resource_group: "new-gpu"})
    assert_incomplete(with_evidence(envelope, [interval(envelope)]))
  end

  test "unknown concurrency and a serialized to unknown edit cannot price new local evidence" do
    configure(%{max_parallel: nil})
    envelope = envelope()
    assert_incomplete(with_evidence(envelope, [interval(envelope)]))

    configure(%{max_parallel: 1})
    evidence = with_evidence(envelope, [interval(envelope)])
    configure(%{max_parallel: nil})
    assert_incomplete(evidence)
  end

  test "missing dispatch budgets, disappearing budgets, and removed endpoints remain UNPRICED" do
    configure(%{max_parallel: 1})
    envelope = envelope()
    evidence = with_evidence(envelope, [interval(envelope)])
    assert_incomplete(with_evidence(envelope, [interval(envelope, %{cost_model: nil})]))

    configure(%{max_parallel: 1, cost_model: nil})
    assert_incomplete(evidence)

    Registry.delete_backend("cost-local")
    assert_incomplete(evidence)
  end

  test "incomplete or ambiguous local evidence cannot fall through to another pricing basis" do
    configure(%{max_parallel: 1})
    envelope = envelope()
    attempt = interval(envelope)

    for evidence <- [
          with_evidence(envelope, [attempt], %{version: 99}),
          with_evidence(envelope, [attempt], %{complete: false}),
          with_evidence(envelope, []),
          with_evidence(envelope, [attempt, attempt]),
          with_evidence(envelope, [Map.delete(attempt, :ledger_basis_complete)]),
          with_evidence(envelope, [Map.put(attempt, :upstream_started_at, nil)]),
          with_evidence(envelope, [Map.put(attempt, :completed_at, "invalid")]),
          with_evidence(envelope, ["invalid"])
        ] do
      assert_incomplete(evidence)
    end
  end

  test "local endpoints without hardware facts preserve explicit token price authority" do
    model = token_model()
    configure(%{max_parallel: 1, cost_model: nil, models: [model]})
    seed_token_prices(model)
    envelope = with_model(envelope(), model)

    evidence =
      with_evidence(envelope, [
        interval(envelope, %{cost_model: nil, ledger_basis_complete: false})
      ])

    settlement = Settlement.prepare(evidence)
    refute settlement.fields.unpriced
    assert Decimal.equal?(settlement.fields.cost_usd, "0.000040")
    assert settlement.fields.cost_provenance == "override"
    # A price-table settlement names its evaluator and nothing else (ADR-0277).
    assert settlement.fields.cost_breakdown == %{"pricing_version" => Tariff.version()}
  end

  test "local endpoints without declared hardware or token rates remain UNPRICED" do
    model = token_model()
    configure(%{cost_model: nil, models: [model]})
    envelope = with_model(envelope(), model)

    assert Table.resolve(model, "input", envelope.requested_at, envelope.backend_id) == :unpriced

    settlement =
      Settlement.prepare(
        with_evidence(envelope, [
          interval(envelope, %{cost_model: nil, ledger_basis_complete: false})
        ])
      )

    assert settlement.fields.unpriced
    assert settlement.fields.cost_usd == nil
    # A price-table settlement names its evaluator and nothing else (ADR-0277).
    assert settlement.fields.cost_breakdown == %{"pricing_version" => Tariff.version()}
  end

  test "local vLLM without hardware facts preserves its captured conditional token tariff" do
    configure(%{engine: :vllm, cost_model: nil})
    envelope = envelope()

    settlement =
      Settlement.prepare(
        with_token_tariff(envelope, [
          interval(envelope, %{cost_model: nil, ledger_basis_complete: false})
        ])
      )

    refute settlement.fields.unpriced
    assert Decimal.equal?(settlement.fields.cost_usd, "0.000040")
    assert settlement.fields.cost_basis == "conditional_tariff"
  end

  test "historical hardware facts still fence token fallback after budget or endpoint removal" do
    model = token_model()
    configure(%{max_parallel: 1, models: [model]})
    seed_token_prices(model)
    envelope = with_model(envelope(), model)
    evidence = with_evidence(envelope, [interval(envelope, %{ledger_basis_complete: false})])

    assert_incomplete(evidence)
    configure(%{max_parallel: 1, cost_model: nil, models: [model]})
    assert_incomplete(evidence)
    Registry.delete_backend(envelope.backend_id)
    assert_incomplete(evidence)
  end

  test "earlier local work preserves the final cloud attempt's captured tariff" do
    configure(%{id: "cost-cloud", engine: :cloud, location: :cloud, cost_model: nil})
    local = envelope()

    cloud = %{local | backend_id: "cost-cloud", resolved_model: "cloud-model"}
    cloud = with_token_tariff(cloud, [interval(local)])

    settlement = Settlement.prepare(cloud)
    refute settlement.fields.unpriced
    assert Decimal.equal?(settlement.fields.cost_usd, "0.000040")
    assert settlement.fields.cost_basis == "conditional_tariff"
  end
end
