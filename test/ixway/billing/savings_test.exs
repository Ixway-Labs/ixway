defmodule Ixway.Billing.SavingsTest do
  @moduledoc """
  The savings ledger is the invoice. It must be auditable end to end, which
  decomposes into three properties this file pins:

  * the period total is exactly `Σ(baseline − actual)` over the rows that had
    both, and over nothing else;
  * a row that could not be priced on either side is *excluded and counted*,
    never folded in as a zero saving;
  * every billable row records the inputs and methodology version that produced
    it, so a methodology correction re-derives history instead of mutating it.

  The last one is the difference between a number and an auditable number, and
  it is checked as an invariant rather than only as an assertion here — see
  `Savings.identity_findings/1`, which `mix ixway.audit` runs against recorded
  traffic.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Billing.Savings
  alias Ixway.Gateway.{Keys, Registry, RoutingDecision}
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, Ledger, RequestRecord}
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Pricing.Table

  doctest Ixway.Billing.Savings, only: [figures: 2]

  @baseline_model "savings-baseline-model"
  @cheap_model "savings-cheap-model"
  @free_model "savings-unpriced-model"

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway, [])
    on_exit(fn -> Observe.sync() end)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _count} =
      Table.put_rows([
        price(@baseline_model, "input", "30.00"),
        price(@baseline_model, "output", "150.00"),
        price(@cheap_model, "input", "3.00"),
        price(@cheap_model, "output", "15.00")
      ])

    declare_baseline!(@baseline_model)
    :ok
  end

  defp price(pattern, usage_type, per_million) do
    %{
      pattern: pattern,
      usage_type: usage_type,
      usd_per_million: Decimal.new(per_million),
      effective_from: ~U[2026-01-01 00:00:00Z],
      provenance: "catalog"
    }
  end

  # The declared override (ADR-0270): most of this module is about one
  # declared reference. The requested default is tested where it is named.
  defp declare_baseline!(model, basis \\ :declared) do
    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.merge(Application.get_env(:ixway, Ixway.Gateway, []),
        baseline: %{
          model: model,
          effective_from: ~U[2026-01-01 00:00:00Z],
          ref: "contract-test-1",
          basis: basis
        }
      )
    )

    Registry.reload()
  end

  defp settle!(attrs) do
    base = %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{
        id: "savings-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      request_body: ~s({"model":"savings","messages":[]}),
      egress_path: :passthrough
    }

    Observe.emit(struct!(base, attrs))
  end

  # 1M input tokens routed to the cheap model: baseline $30, actual $3,
  # saving $27 per request.
  defp settle_saving!(overrides \\ []) do
    # The billing-side tag rides the routing decision; the envelope stopped
    # carrying it as a field of its own (that slot now holds `shape`).
    {policy_source, overrides} = Keyword.pop(overrides, :policy_source)

    overrides =
      if policy_source,
        do:
          Keyword.put(overrides, :routing_decision, %RoutingDecision{
            policy_source: policy_source
          }),
        else: overrides

    settle!(
      Keyword.merge(
        [
          requested_model: @baseline_model,
          resolved_model: @cheap_model,
          backend_id: "backend-cloud",
          usage_override: %{"input_tokens" => 1_000_000, "output_tokens" => 0}
        ],
        overrides
      )
    )
  end

  defp period, do: {DateTime.add(DateTime.utc_now(), -3600, :second), DateTime.utc_now()}

  defp statement do
    {from, to} = period()
    Savings.statement(from, to)
  end

  defp assert_decimal(actual, expected) do
    assert %Decimal{} = actual, "expected a Decimal, got #{inspect(actual)}"

    assert Decimal.compare(actual, Decimal.new(expected)) == :eq,
           "expected #{expected}, got #{actual}"
  end

  describe "the period total" do
    test "is the sum of baseline minus actual over the rows that had both" do
      settle_saving!()
      settle_saving!()
      Observe.sync()

      statement = statement()

      assert statement.billable_requests == 2
      assert_decimal(statement.gross_saving_usd, "54")
      assert_decimal(statement.baseline_cost_usd, "60")
      assert_decimal(statement.actual_cost_usd, "6")

      # The identity that makes the number checkable rather than asserted.
      assert_decimal(
        Decimal.sub(statement.baseline_cost_usd, statement.actual_cost_usd),
        Decimal.to_string(statement.gross_saving_usd, :normal)
      )
    end

    test "excludes and counts a row whose actual could not be priced" do
      settle_saving!()
      settle_saving!(resolved_model: @free_model)
      Observe.sync()

      statement = statement()

      assert statement.requests == 2
      assert statement.billable_requests == 1
      # $27, not $27 plus a confident zero for the unpriced row.
      assert_decimal(statement.gross_saving_usd, "27")
      assert statement.coverage.unpriced_actual == 1
      assert statement.coverage.excluded == 1
    end

    test "a request the pricing policy costed counts on its own row, never as saved" do
      {:ok, _} = Settings.put("pricing.subscription_requests", "zero")
      on_exit(fn -> :ets.delete(SettingsCache.table(), "pricing.subscription_requests") end)

      subscription = %RoutingDecision{
        feature_values: %{subscription_cost_basis: :subscription}
      }

      settle_saving!()
      settle_saving!(routing_decision: subscription)
      Observe.sync()

      statement = statement()

      # A policy $0 against a $30 baseline is not a $30 saving (ADR-0300).
      assert statement.billable_requests == 1
      assert_decimal(statement.gross_saving_usd, "27")
      assert statement.coverage.excluded == 1
      assert statement.coverage.policy_zero_actual == 1
      assert statement.coverage.estimated_actual == 0
      assert statement.coverage.unpriced_actual == 0

      row = Repo.one(from r in RequestRecord, where: r.cost_basis == "policy_zero")
      assert %Decimal{} = row.baseline_cost_usd
      assert row.saving_usd == nil
    end

    test "distinguishes an unpriced baseline from no baseline at all" do
      # An unpriced baseline: the declaration exists and names a model with no
      # price row, so the counterfactual was attempted and failed.
      declare_baseline!("savings-baseline-with-no-price-row")
      settle_saving!()
      # Drained before the declaration changes: the counterfactual is computed
      # at settlement and reads whatever baseline is in force *then*, so an
      # un-drained emit would be priced against the next declaration.
      Observe.sync()

      # No baseline declared: nothing was attempted. Conflating the two hides
      # a missing contract behind a missing price.
      Application.put_env(
        :ixway,
        Ixway.Gateway,
        Keyword.put(Application.get_env(:ixway, Ixway.Gateway, []), :baseline, nil)
      )

      Registry.reload()
      # With no declaration a request that named a priced model is still
      # measured against it, so only one that named none records nothing.
      settle_saving!(requested_model: nil)
      Observe.sync()

      statement = statement()

      assert statement.coverage.unpriced_baseline == 1
      assert statement.coverage.no_baseline_declared == 1
      assert statement.billable_requests == 0
      assert statement.gross_saving_usd == nil
    end

    test "a period that saved nothing reports nil, not zero" do
      settle_saving!(resolved_model: @free_model)
      Observe.sync()

      statement = statement()

      assert statement.requests == 1
      assert statement.gross_saving_usd == nil
      assert statement.billable_saving_usd == nil
    end
  end

  describe "ixway-consumed netting (ADR-0009's first slice)" do
    defp extraction_key! do
      {:ok, key, _token} =
        Keys.create_key(%{
          name: "labeler-#{System.unique_integer([:positive])}",
          role: "extraction"
        })

      on_exit(fn -> {:ok, _revoked} = Keys.revoke_key(key.name) end)
      key
    end

    test "an extraction call settles distinguishable and the netting line subtracts it" do
      settle_saving!()
      # The self path: same wire, but through a role-flagged key. Its $27
      # "saving" must not enter the billable set — billing a share of savings
      # our own labeling calls generated would be indefensible — and its $3
      # actual cost is the consumed spend the net subtracts.
      settle_saving!(key: extraction_key!())
      Observe.sync()

      statement = statement()

      assert statement.billable_requests == 1
      assert_decimal(statement.gross_saving_usd, "27")

      assert statement.ixway_consumed.requests == 1
      assert statement.ixway_consumed.unpriced == 0
      assert_decimal(statement.ixway_consumed.cost_usd, "3")
      assert_decimal(statement.net_saving_usd, "24")
      assert_decimal(statement.billable_saving_usd, "24")
    end

    # Pins how Spend's "Saved vs baseline" tile relates to Savings' "Saved". Spend
    # and Overview read `Ledger.summary/1`, whose rollup is keyed by hour,
    # model and backend and so cannot tell whose request it was; this
    # statement reads customer traffic only. The counterfactual is computed
    # for every request whatever its class, so Spend's figure is this page's
    # gross figure plus the "saving" ixway's own calls recorded — never the
    # net figure, which also subtracts what those calls cost.
    test "Spend's saved figure is the statement's gross figure plus ixway's own calls' savings" do
      settle_saving!()
      settle_saving!(key: extraction_key!())
      Observe.sync()

      {from, to} = period()
      statement = Savings.statement(from, to)
      spend = Ledger.summary(from)

      own_saving =
        Repo.one(
          from r in RequestRecord,
            where: r.requested_at >= ^from,
            where: r.request_class in ^Eligibility.self_traffic_classes(),
            select: sum(r.saving_usd)
        )

      assert_decimal(own_saving, "27")
      assert_decimal(statement.gross_saving_usd, "27")
      assert_decimal(statement.net_saving_usd, "24")
      assert_decimal(spend.saving_usd, "54")
      assert_decimal(spend.saving_usd, Decimal.add(statement.gross_saving_usd, own_saving))
    end

    test "with no extraction traffic the net is the billable figure" do
      settle_saving!()
      Observe.sync()

      statement = statement()

      assert statement.ixway_consumed == %{requests: 0, cost_usd: nil, unpriced: 0}
      assert_decimal(statement.net_saving_usd, "27")
      assert_decimal(statement.billable_saving_usd, "27")
    end

    test "unpriced extraction spend is counted loudly, never a silent $0" do
      settle_saving!()
      settle_saving!(key: extraction_key!(), resolved_model: @free_model)
      Observe.sync()

      statement = statement()

      assert statement.ixway_consumed.requests == 1
      assert statement.ixway_consumed.unpriced == 1
      assert statement.ixway_consumed.cost_usd == nil
      assert_decimal(statement.gross_saving_usd, "27")
      # An unknown cost is never subtracted as zero, so neither the net nor
      # the floored figure computed from it is known.
      assert statement.net_saving_usd == nil
      assert statement.billable_saving_usd == nil
      assert statement.share_usd == nil
      # Retired (ADR-0303): nil for this release.
      assert statement.share_rate == nil and statement.estimated_share_usd == nil
      assert "overhead_unpriced" in statement.billing_reasons
    end

    test "consumed spend can turn the net negative, and only the floored figure stops at zero" do
      settle_saving!(usage_override: %{"input_tokens" => 100_000, "output_tokens" => 0})

      key = extraction_key!()
      settle_saving!(key: key)
      settle_saving!(key: key)
      Observe.sync()

      statement = statement()

      # $2.70 saved, $6 consumed: the net is the loss, unfloored, as a
      # statement reports it — and the floored figure owes nothing, because
      # owes-us-nothing is not owed-by-us.
      assert_decimal(statement.gross_saving_usd, "2.70")
      assert_decimal(statement.ixway_consumed.cost_usd, "6")
      assert_decimal(statement.net_saving_usd, "-3.30")
      assert_decimal(statement.billable_saving_usd, "0")
    end

    test "a period with no measured savings nets nil, however much was consumed" do
      settle_saving!(key: extraction_key!())
      Observe.sync()

      statement = statement()

      assert statement.gross_saving_usd == nil
      assert_decimal(statement.ixway_consumed.cost_usd, "3")
      assert statement.net_saving_usd == nil
    end
  end

  describe "ask questions net beside extraction (ADR-0069)" do
    defp ask_key! do
      {:ok, key, _token} =
        Keys.create_key(%{name: "ask-#{System.unique_integer([:positive])}", role: "ask"})

      on_exit(fn -> {:ok, _revoked} = Keys.revoke_key(key.name) end)
      key
    end

    test "an ask call settles as ixway_ask and the netting subtracts it" do
      settle_saving!()
      settle_saving!(key: ask_key!())
      Observe.sync()

      assert Repo.one(
               from r in RequestRecord,
                 where: r.request_class == "ixway_ask",
                 select: count(r.id)
             ) == 1

      statement = statement()

      assert statement.billable_requests == 1
      assert statement.ixway_consumed.requests == 1
      assert_decimal(statement.ixway_consumed.cost_usd, "3")
      assert_decimal(statement.net_saving_usd, "24")
    end
  end

  describe "classification escalations net beside extraction (ADR-0009)" do
    defp classification_key! do
      {:ok, key, _token} =
        Keys.create_key(%{
          name: "ladder-#{System.unique_integer([:positive])}",
          role: "classification"
        })

      on_exit(fn -> {:ok, _revoked} = Keys.revoke_key(key.name) end)
      key
    end

    test "a classification call settles distinguishable and the netting subtracts it" do
      # The parity claim: same wire, `role: classification` key —
      # the row must be tellable apart from extraction's, and the net must
      # subtract it all the same.
      settle_saving!()
      settle_saving!(key: classification_key!())
      Observe.sync()

      assert Repo.one(
               from r in RequestRecord,
                 where: r.request_class == "ixway_classification",
                 select: count(r.id)
             ) == 1

      statement = statement()

      assert statement.billable_requests == 1
      assert_decimal(statement.gross_saving_usd, "27")
      assert statement.ixway_consumed.requests == 1
      assert_decimal(statement.ixway_consumed.cost_usd, "3")
      assert_decimal(statement.net_saving_usd, "24")
    end

    test "extraction and classification subtract together in one consumed line" do
      settle_saving!()
      settle_saving!(key: extraction_key!())
      settle_saving!(key: classification_key!())
      Observe.sync()

      statement = statement()

      assert statement.billable_requests == 1
      assert statement.ixway_consumed.requests == 2
      assert_decimal(statement.ixway_consumed.cost_usd, "6")
      assert_decimal(statement.net_saving_usd, "21")
    end
  end

  describe "the three figures, in the statement's order" do
    defp own(cost, unpriced \\ 0),
      do: %{requests: 1, cost_usd: cost && Decimal.new(cost), unpriced: unpriced}

    defp figures(gross, consumed), do: Savings.figures(gross && Decimal.new(gross), consumed)

    test "a loss period: the net subtracts own use from the loss, and only the floor stops at zero" do
      # Before the statement's order this read net $0 (floored, then
      # floored again); a statement reads net −$7 and billable $0.
      %{gross_saving_usd: saved, net_saving_usd: net, billable_saving_usd: floored} =
        figures("-5", own("2"))

      assert_decimal(saved, "-5")
      assert_decimal(net, "-7")
      assert_decimal(floored, "0")
    end

    test "a profitable period nets own use and the floor changes nothing" do
      %{gross_saving_usd: saved, net_saving_usd: net, billable_saving_usd: floored} =
        figures("10", own("3"))

      assert_decimal(saved, "10")
      assert_decimal(net, "7")
      assert_decimal(floored, "7")
    end

    test "own use with an unpriced request makes the net and the floored figure unknown" do
      assert %{gross_saving_usd: saved, net_saving_usd: nil, billable_saving_usd: nil} =
               figures("10", own("3", 1))

      assert_decimal(saved, "10")
      assert %{net_saving_usd: nil, billable_saving_usd: nil} = figures("-5", own(nil, 1))
    end

    test "no own use subtracts nothing, and no saving nets nothing" do
      none = %{requests: 0, cost_usd: nil, unpriced: 0}

      assert %{net_saving_usd: net, billable_saving_usd: floored} = figures("-5", none)
      assert_decimal(net, "-5")
      assert_decimal(floored, "0")

      assert figures(nil, own("3")) ==
               %{gross_saving_usd: nil, net_saving_usd: nil, billable_saving_usd: nil}
    end
  end

  describe "the zero floor" do
    test "a period that cost more than the baseline bills nothing but reports the loss" do
      # Routed to a model dearer than the declared baseline: a real negative
      # saving, which ADR-0009 settles at zero without hiding.
      settle!(
        requested_model: @cheap_model,
        resolved_model: @baseline_model,
        backend_id: "backend-cloud",
        usage_override: %{"input_tokens" => 1_000_000, "output_tokens" => 1_000_000}
      )

      settle_saving!(usage_override: %{"input_tokens" => 100_000, "output_tokens" => 0})
      Observe.sync()

      statement = statement()

      # Baseline == actual on the dear row (same model), +$2.70 on the cheap
      # one, so this period is positive; force the negative case directly.
      assert Decimal.compare(statement.gross_saving_usd, 0) != :lt

      floored = Savings.apply_floor(Decimal.new("-12.50"))
      assert_decimal(floored, "0")
      assert_decimal(Savings.apply_floor(Decimal.new("12.50")), "12.5")
      assert Savings.apply_floor(nil) == nil
    end
  end

  describe "auditability" do
    test "the statement names the chain rows it covers" do
      settle_saving!()
      settle_saving!()
      Observe.sync()

      [chain] = statement().chains

      assert chain.rows == 2
      assert chain.to_seq - chain.from_seq == 1
      assert is_binary(chain.chain_id)
    end

    test "the methodology version behind every billable row is carried" do
      settle_saving!()
      Observe.sync()

      assert statement().methodology_versions == %{3 => 1}
      assert statement().baseline_bases == %{"declared_override" => 1}
    end

    test "a window spanning both bases names each rather than mixing them silently" do
      settle_saving!()
      Observe.sync()

      # The requested default: priced at the model each request asked for.
      declare_baseline!(@baseline_model, :requested)
      settle_saving!(requested_model: @baseline_model)
      Observe.sync()

      statement = statement()
      assert statement.methodology_versions == %{3 => 1, 4 => 1}
      assert statement.baseline_bases == %{"declared_override" => 1, "requested" => 1}
    end

    test "identity_findings is silent on a sound ledger and loud on a doctored one" do
      settle_saving!()
      Observe.sync()

      since = DateTime.add(DateTime.utc_now(), -3600, :second)
      assert Savings.identity_findings(since) == []

      # Restate the saving without touching its inputs — the edit a party with
      # database access would make, and the one the ledger exists to expose.
      {1, _} =
        Repo.update_all(
          from(r in RequestRecord, where: not is_nil(r.saving_usd)),
          set: [saving_usd: Decimal.new("999")]
        )

      findings = Savings.identity_findings(since)
      assert findings != []
      assert Enum.any?(findings, &(&1 =~ "does not equal"))
    end

    test "a saving recorded without its inputs is a finding, not a billable row" do
      settle_saving!()
      Observe.sync()

      since = DateTime.add(DateTime.utc_now(), -3600, :second)

      {1, _} =
        Repo.update_all(
          from(r in RequestRecord, where: not is_nil(r.saving_usd)),
          set: [counterfactual: nil]
        )

      assert Enum.any?(Savings.identity_findings(since), &(&1 =~ "no recorded inputs"))
    end
  end

  describe "the per-mechanism diagnostic" do
    test "partitions the same rows the total sums, and says it is approximate" do
      settle_saving!()
      settle_saving!(resolved_model: @baseline_model, backend_id: "backend-cloud")
      Observe.sync()

      {from, to} = period()
      breakdown = Savings.mechanisms(from, to)

      assert breakdown.approximate?

      # Every billable row is in exactly one mechanism, so the partition's
      # counts add to the statement's — the *naming* is the approximate part,
      # not the arithmetic.
      total = breakdown.rows |> Enum.map(& &1.requests) |> Enum.sum()
      assert total == statement().billable_requests

      mechanisms = Enum.map(breakdown.rows, & &1.mechanism)
      assert :model_substitution in mechanisms
    end
  end

  describe "sidecar holdout comparison" do
    test "computes incremental savings from the same ledger arithmetic in both arms" do
      for _request <- 1..2 do
        settle_saving!(session: session("guided-session"), policy_source: :sidecar)
      end

      settle_saving!(
        session: session("holdout-session"),
        policy_source: :holdout,
        resolved_model: @baseline_model
      )

      Observe.sync()

      {from, to} = period()
      comparison = Savings.holdout_comparison(from, to)

      assert comparison.state == :ready
      assert comparison.sidecar.requests == 2
      assert comparison.holdout.requests == 1
      assert_decimal(comparison.sidecar.gross_saving_usd, "54")
      assert_decimal(comparison.holdout.gross_saving_usd, "0")
      assert_decimal(comparison.incremental_saving_usd, "54")
    end

    test "the audit flags a session that changed experiment arms" do
      settle_saving!(session: session("flipped-session"), policy_source: :sidecar)
      settle_saving!(session: session("flipped-session"), policy_source: :holdout)
      Observe.sync()

      findings = Savings.holdout_findings(elem(period(), 0))
      assert Enum.any?(findings, &(&1 =~ "flipped-session" and &1 =~ "both holdout arms"))
    end

    test "one arm is an insufficient experiment, never a zero-effect claim" do
      settle_saving!(session: session("guided-only"), policy_source: :sidecar)
      Observe.sync()

      {from, to} = period()
      comparison = Savings.holdout_comparison(from, to)

      assert comparison.state == :insufficient_data
      assert comparison.incremental_saving_usd == nil
    end

    test "generated identities are excluded from both arms and can never enter holdout" do
      settle_saving!(
        session: %{id: Ecto.UUID.generate(), agent_id: nil, parent: nil, source: "generated"},
        policy_source: :sidecar
      )

      settle_saving!(
        session: %{id: Ecto.UUID.generate(), agent_id: nil, parent: nil, source: "generated"},
        policy_source: :holdout
      )

      Observe.sync()
      {from, to} = period()
      comparison = Savings.holdout_comparison(from, to)

      assert comparison.sidecar.requests == 0
      assert comparison.holdout.requests == 0
      assert comparison.state == :insufficient_data
      assert Enum.any?(Savings.holdout_findings(from), &(&1 =~ "no stable asserted session"))
    end
  end

  defp session(id) do
    %{id: id, agent_id: nil, parent: nil, source: "client_header"}
  end
end
