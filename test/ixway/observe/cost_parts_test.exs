defmodule Ixway.Observe.CostPartsTest do
  @moduledoc """
  Every total that can include an amount the pricing policy supplied
  (ADR-0300) keeps that part countable. Requests settle through the real
  writer under each local policy, and the hour buckets, the raw edge hour,
  the spend slices, the audit and a rebuild all agree on the estimated amount
  and the $0.00-by-policy count. Settings live in a shared cache, so this
  module is not async.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Registry, RoutingDecision}
  alias Ixway.Observe
  alias Ixway.Observe.{CostParts, Envelope, Ledger, Rollups, Spend}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Pricing.{Table, UndeclaredPrice}

  @local "cost-parts-local"

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()

      for traffic <- [:local, :subscription],
          do: :ets.delete(SettingsCache.table(), UndeclaredPrice.key(traffic))
    end)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: @local,
          engine: :ollama,
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          models: ["estimated-model", "zero-model", "declared-model"]
        }
      ],
      aliases: [],
      intents: [],
      baseline: nil
    )

    Registry.reload()

    # A catalogue listing for the estimated model, and a declared override
    # for the declared one; the zero model has neither.
    {:ok, _} =
      Table.put_rows(
        for {model, provenance, backend, source} <- [
              {"estimated-model", "catalog", nil, nil},
              {"declared-model", "override", @local, "cost-parts-test"}
            ],
            {meter, rate} <- [{"input", "1"}, {"output", "2"}] do
          %{
            pattern: model,
            backend_id: backend,
            usage_type: meter,
            usd_per_million: Decimal.new(rate),
            effective_from: ~U[2026-01-01 00:00:00Z],
            provenance: provenance,
            source_ref: source
          }
        end
      )

    Table.refresh()
    :ok
  end

  defp policy(value), do: {:ok, _} = Settings.put(UndeclaredPrice.key(:local), value)

  # A standalone local request with 1M input and 1M output tokens, settled
  # through the writer as the gateway would record it.
  defp settle!(model, at) do
    interval = %{
      backend_id: @local,
      resource_key: @local,
      cost_model: nil,
      local_token_default: true,
      ledger_basis_complete: true,
      upstream_started_at: DateTime.to_iso8601(at),
      completed_at: DateTime.to_iso8601(DateTime.add(at, 1_000, :millisecond))
    }

    Observe.emit(%Envelope{
      ingress_dialect: :openai_chat,
      method: "POST",
      path: "/v1/chat/completions",
      requested_at: at,
      upstream_started_at: at,
      completed_at: DateTime.add(at, 1_000, :millisecond),
      status: :ok,
      http_status: 200,
      stream: false,
      requested_model: model,
      resolved_model: model,
      backend_id: @local,
      session: %{
        id: "cost-parts-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      request_body: ~s({"model":"#{model}","messages":[]}),
      response_body: "{}",
      egress_path: :req_llm,
      usage_override: %{"input_tokens" => 1_000_000, "output_tokens" => 1_000_000},
      routing_decision: %RoutingDecision{
        feature_values: %{
          local_resource_usage: %{version: 1, complete: true, intervals: [interval]}
        }
      }
    })
  end

  # One estimate ($3), two at $0.00 by policy and one declared ($3).
  defp settle_corpus!(at) do
    policy("api_equivalent")
    settle!("estimated-model", at)
    Observe.sync()

    policy("zero")
    settle!("zero-model", at)
    settle!("zero-model", at)
    settle!("declared-model", at)
    Observe.sync()
  end

  defp assert_parts(counters) do
    assert counters.estimated_rows == 1
    assert Decimal.equal?(counters.estimated_cost_usd, 3)
    assert counters.policy_zero_rows == 2
  end

  test "the hour buckets count the estimate and the $0.00-by-policy requests apart" do
    now = DateTime.utc_now()
    settle_corpus!(DateTime.add(now, -2 * 3600, :second))
    since = DateTime.add(now, -3 * 3600, :second)

    summary = Ledger.summary(since)
    assert summary.requests == 4
    assert Decimal.equal?(summary.cost_usd, 6)
    assert_parts(summary)

    assert Decimal.equal?(
             CostParts.declared_usd(summary.cost_usd, CostParts.labels(summary).estimated_usd),
             3
           )

    by_model = Map.new(Ledger.by_model(since), &{&1.model, &1})
    assert by_model["estimated-model"].estimated_rows == 1
    assert by_model["zero-model"].policy_zero_rows == 2
    assert by_model["declared-model"].estimated_rows == 0
    assert by_model["declared-model"].policy_zero_rows == 0

    [backend] = Enum.filter(Spend.by_dimension(:backend, since), &(&1.value == @local))
    assert_parts(backend)

    assert Rollups.conservation_findings(since) == []
    assert Spend.conservation_findings(since) == []
  end

  test "the partial edge hour reads them from raw rows the way the buckets count them" do
    hour = DateTime.utc_now() |> DateTime.truncate(:second) |> Observe.Coerce.beginning_of_hour()
    settle_corpus!(hour)

    assert_parts(Rollups.summary(hour))
    [backend] = Enum.filter(Spend.by_dimension(:backend, hour), &(&1.value == @local))
    assert_parts(backend)
  end

  test "buckets written before the counters read zero; the audit notices and a rebuild restores" do
    now = DateTime.utc_now()
    settle_corpus!(DateTime.add(now, -2 * 3600, :second))
    since = DateTime.add(now, -3 * 3600, :second)

    for table <- ["ledger_rollups", "spend_rollups"] do
      Repo.update_all(from(r in table),
        set: [estimated_rows: 0, estimated_cost_usd: 0, policy_zero_rows: 0]
      )
    end

    assert Ledger.summary(since).estimated_rows == 0
    assert [finding] = Rollups.conservation_findings(since)
    assert finding =~ "0 estimated request(s)"
    assert finding =~ "the raw ledger holds 1 ($3)"
    assert Enum.any?(Spend.conservation_findings(since), &(&1 =~ "estimated request(s)"))

    :ok = Rollups.rebuild()
    :ok = Spend.rebuild()

    assert_parts(Ledger.summary(since))
    assert Rollups.conservation_findings(since) == []
    assert Spend.conservation_findings(since) == []
  end

  describe "part/1" do
    test "reads the stored row, the legacy local default included" do
      assert CostParts.part(%{unpriced: true, cost_usd: nil}) == :unpriced

      assert CostParts.part(%{
               unpriced: false,
               cost_usd: "1.5",
               cost_basis: "estimated_api_equivalent"
             }) == :estimated

      assert CostParts.part(%{
               unpriced: false,
               cost_usd: Decimal.new(0),
               cost_basis: "policy_zero"
             }) ==
               :policy_zero

      assert CostParts.part(%{
               unpriced: false,
               cost_usd: Decimal.new(0),
               cost_basis: nil,
               cost_provenance: "local_default"
             }) == :policy_zero

      assert CostParts.part(%{
               unpriced: false,
               cost_usd: Decimal.new(2),
               cost_basis: nil,
               cost_provenance: "override"
             }) == :declared
    end

    test "a tail broadcast's string amount folds like a ledger row's" do
      acc =
        %{requests: 1}
        |> CostParts.add_row(%{
          unpriced: false,
          cost_usd: "0.25",
          cost_basis: "estimated_api_equivalent"
        })
        |> CostParts.add_row(%{unpriced: false, cost_usd: "0", cost_basis: "policy_zero"})

      assert acc.requests == 1
      assert acc.estimated_rows == 1
      assert Decimal.equal?(acc.estimated_cost_usd, "0.25")
      assert acc.policy_zero_rows == 1
    end

    test "labels say nothing when no part was counted" do
      assert CostParts.labels(%{}) == %{estimated_usd: nil, policy_zero: 0}
      assert CostParts.declared_usd(nil, nil) == nil
      assert Decimal.equal?(CostParts.declared_usd(Decimal.new(5), Decimal.new(2)), 3)
    end
  end
end
