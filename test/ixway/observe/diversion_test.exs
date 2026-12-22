defmodule Ixway.Observe.DiversionTest do
  @moduledoc """
  Diversion cost turned into a capacity recommendation.

  **These are fixtures, and that is a known weakness here specifically.** The
  real traffic observed so far contains zero diversions — every request went
  straight to the cloud backend — so unlike every other cost report this one has
  never been run against real traffic. ADR-0015 is explicit about what fixtures
  cannot catch, and the thing most likely to be wrong is the shape of a *real*
  diverted routing decision rather than the arithmetic over it. Run
  `mix ixway.audit` and this report against a deployment that actually diverts
  before trusting the number.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Registry
  alias Ixway.Observe.Diversion

  @backend "local-gpu"

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway, [])

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  defp declare_backend!(cost_model) do
    # These capacity fixtures isolate capital cost. Zero electricity/power is
    # an explicit declaration, rather than an absent fact treated as free.
    cost_model =
      if is_map(cost_model),
        do: Map.merge(%{idle_watts: 0, peak_watts: 0, usd_per_kwh: 0}, cost_model),
        else: cost_model

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.merge(Application.get_env(:ixway, Ixway.Gateway, []),
        backends: [
          %{
            id: @backend,
            base_url: "http://localhost:1",
            dialect: :anthropic,
            engine: :ollama,
            auth: :none,
            models: ["m"],
            max_parallel: 1,
            cost_model: cost_model
          }
        ],
        aliases: []
      )
    )

    Registry.reload()
  end

  # A diverted request: the local candidate was attempted, came back saturated,
  # and the cloud served it at `cost`.
  defp insert_diverted!(inflight, limit, cost, opts \\ []) do
    outcome =
      if Keyword.get(opts, :legacy) do
        "{:diverted, #{inflight}, #{limit}}"
      else
        %{"kind" => "diverted", "inflight" => inflight, "limit" => limit}
      end

    insert_request!(
      %{
        "attempts" => [
          %{"target" => %{"backend" => @backend, "model" => "m"}, "outcome" => outcome},
          %{
            "target" => %{"backend" => "cloud", "model" => "m"},
            "outcome" => %{"kind" => "relayed"}
          }
        ]
      },
      cost
    )
  end

  defp insert_undiverted!(cost) do
    insert_request!(
      %{
        "attempts" => [
          %{
            "target" => %{"backend" => @backend, "model" => "m"},
            "outcome" => %{"kind" => "relayed"}
          }
        ]
      },
      cost
    )
  end

  defp insert_request!(routing_decision, cost) do
    seq = System.unique_integer([:positive, :monotonic])

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.bingenerate(),
        requested_at: DateTime.utc_now(),
        status: "ok",
        http_status: 200,
        cost_usd: cost && Decimal.new(cost),
        unpriced: is_nil(cost),
        routing_decision: routing_decision,
        idempotency_key: :crypto.hash(:sha256, "divert-#{seq}"),
        chain_id: "divert-test",
        chain_seq: seq,
        row_hash: :crypto.hash(:sha256, "divert-row-#{seq}"),
        hash_version: 1,
        inserted_at: DateTime.utc_now()
      }
    ])
  end

  # An hour-long window, so the 730-hour monthly rate is a clean multiple.
  defp report do
    to = DateTime.utc_now() |> DateTime.add(60, :second)
    Diversion.report(DateTime.add(to, -3600, :second), to)
  end

  defp row, do: report().backends |> Enum.find(&(&1.backend_id == @backend))

  defp assert_decimal(actual, expected) do
    assert Decimal.compare(actual, Decimal.new(expected)) == :eq,
           "expected #{expected}, got #{actual}"
  end

  describe "the comparison" do
    test "diverted spend is normalized to a monthly rate beside the node's own" do
      # $12,000 amortized over 12 months plus no draw = $1,000/month at 730h.
      declare_backend!(%{capital_usd: 730_000, amortization_months: 1_000})
      insert_diverted!(1, 1, "1.00")
      insert_diverted!(2, 1, "1.00")

      row = row()

      assert row.diverted_requests == 2
      assert_decimal(row.diverted_cost_usd, "2")
      # $2 in one hour → $1,460 over 730.
      assert_decimal(row.diverted_monthly_usd, "1460")
      assert_decimal(row.node_monthly_usd, "730")
      assert row.pays_for_itself?
    end

    test "a node that costs more than the traffic it would absorb says so" do
      declare_backend!(%{capital_usd: 7_300_000, amortization_months: 1_000})
      insert_diverted!(1, 1, "1.00")

      refute row().pays_for_itself?
    end

    test "an undeclared cost model answers 'cannot tell', not 'no'" do
      declare_backend!(nil)
      insert_diverted!(1, 1, "1.00")

      row = row()

      assert row.node_monthly_usd == nil
      # `nil`, never `false`: rendering "we did not compute this" as "keep
      # diverting" is how a capacity decision gets made on a missing number.
      assert row.pays_for_itself? == nil
    end
  end

  describe "what one more node would have absorbed" do
    test "counts the diversions whose depth a doubled limit would have held" do
      declare_backend!(%{capital_usd: 730_000, amortization_months: 1_000})
      # limit 1 → a second box makes it 2. Depth 1 fits; depth 5 does not.
      insert_diverted!(1, 1, "1.00")
      insert_diverted!(5, 1, "1.00")

      assert row().absorbable_with_one_more == 1
    end

    test "a legacy inspect-string outcome counts as a diversion and not as absorbable" do
      declare_backend!(%{capital_usd: 730_000, amortization_months: 1_000})
      insert_diverted!(1, 1, "1.00", legacy: true)

      row = row()

      # The string is unambiguous about *that* it diverted and useless about
      # the depth, and those rows are on disk forever.
      assert row.diverted_requests == 1
      assert row.unstructured == 1
      assert row.absorbable_with_one_more == 0
    end
  end

  describe "coverage" do
    test "the share is against every routed request in the window" do
      declare_backend!(%{capital_usd: 730_000, amortization_months: 1_000})
      insert_diverted!(1, 1, "1.00")
      insert_undiverted!("1.00")
      insert_undiverted!("1.00")

      assert_in_delta row().diverted_share, 1 / 3, 0.0001
    end

    test "unpriced diversions report a count and no money" do
      declare_backend!(%{capital_usd: 730_000, amortization_months: 1_000})
      insert_diverted!(1, 1, nil)

      row = row()

      assert row.diverted_requests == 1
      # Unpriced is not zero: what it cost is unknown.
      assert row.diverted_cost_usd == nil
      assert row.diverted_monthly_usd == nil
      assert row.pays_for_itself? == nil
    end

    test "a backend that diverted nothing is absent rather than listed at zero" do
      declare_backend!(%{capital_usd: 730_000, amortization_months: 1_000})
      insert_undiverted!("1.00")

      assert report().backends == []
      refute report().measurable?
    end
  end
end
