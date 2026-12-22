defmodule Ixway.Observe.Extract.PricingTruthTest do
  use Ixway.DataCase, async: true, group: :org_fixture

  alias Ixway.Observe.Extract.Insights
  alias Ixway.Observe.RequestRecord
  alias Ixway.Org
  alias Ixway.Query.Filter
  alias Ixway.WorkforceCorpus

  setup do
    %{corpus: WorkforceCorpus.seed()}
  end

  defp scoped(principal_id),
    do: Filter.new(:requests) |> Filter.put({:principal, :eq, principal_id})

  test "all unpriced contributing requests retain unknown purpose, archetype, turn and product cost",
       %{corpus: c} do
    Repo.update_all(RequestRecord, set: [cost_usd: nil, unpriced: true])
    assert Enum.all?(Insights.purpose_spend(), &is_nil(&1.cost_usd))
    assert Enum.all?(Insights.archetype_spend(), &is_nil(&1.cost_usd))

    assert Enum.all?(Insights.turn_costs(), fn {_id, row} ->
             is_nil(row.cost) and row.priced_requests == 0 and row.unpriced == row.requests
           end)

    products = Insights.product_kind_spend(filter: scoped(c.ann.id))
    assert products.distinct_cost_usd == nil
    assert products.distinct_priced_requests == 0
    assert products.distinct_unpriced > 0
    assert Enum.all?(products.kinds, &is_nil(&1.cost_usd))
    org_products = Org.products(scoped(c.ann.id))
    assert org_products.turn_cost_usd == nil
    assert org_products.producing_priced_requests == 0
    assert org_products.producing_unpriced_requests == org_products.producing_requests
  end

  test "measured zero is preserved rather than relabeled unknown", %{corpus: c} do
    Repo.update_all(RequestRecord, set: [cost_usd: Decimal.new(0), unpriced: false])
    assert Enum.all?(Insights.purpose_spend(), &Decimal.equal?(&1.cost_usd, 0))
    assert Enum.all?(Insights.archetype_spend(), &Decimal.equal?(&1.cost_usd, 0))

    assert Enum.all?(Insights.turn_costs(), fn {_id, row} ->
             Decimal.equal?(row.cost, 0) and row.priced_requests == row.requests and
               row.unpriced == 0
           end)

    products = Insights.product_kind_spend(filter: scoped(c.ann.id))
    assert Decimal.equal?(products.distinct_cost_usd, 0)
    assert products.distinct_priced_requests > 0
    assert products.distinct_unpriced == 0
    assert Decimal.equal?(Org.products(scoped(c.ann.id)).turn_cost_usd, 0)
  end

  test "mixed reads keep known subtotal and unknown request coverage; unrelated products do not enter a scope",
       %{corpus: c} do
    Repo.update_all(RequestRecord, set: [cost_usd: nil, unpriced: true])

    Repo.update_all(from(r in RequestRecord, where: r.serving_turn_id == ^c.turns.t1.id),
      set: [cost_usd: Decimal.new("0.10"), unpriced: false]
    )

    buckets = Insights.purpose_spend()
    assert Decimal.equal?(hd(buckets).cost_usd, "0.10")
    assert Enum.any?(buckets, &is_nil(&1.cost_usd))
    assert Enum.sum_by(buckets, & &1.unpriced) == 6

    Repo.update_all(from(r in RequestRecord, where: r.serving_turn_id == ^c.turns.t2.id),
      set: [serving_turn_id: c.turns.t1.id]
    )

    ann = Org.products(scoped(c.ann.id))
    assert Decimal.equal?(ann.turn_cost_usd, "0.10")
    assert ann.producing_priced_requests == 1
    assert ann.producing_unpriced_requests == 1
    assert ann.producing_requests == 2
    bob = Insights.product_kind_spend(filter: scoped(c.bob.id))
    assert bob.kinds == []
    assert bob.distinct_cost_usd == nil
    assert bob.distinct_requests == 0

    assert Enum.all?(Insights.archetype_spend(), fn row ->
             is_nil(row.cost_usd) or Decimal.equal?(row.cost_usd, "0.10")
           end)
  end
end
