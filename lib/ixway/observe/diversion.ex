defmodule Ixway.Observe.Diversion do
  @moduledoc """
  What diverting to paid cloud cost, and whether another box would have been
  cheaper.

  "You diverted 14% at $2,100 last month; a fourth node costs $X" is the whole
  report. Both halves already existed and neither was ever read: the gateway
  records every diversion in the routing decision with the depth and limit that
  caused it, and the on-prem cost model
  (ADR-0010 keeps them separate on purpose)
  knows what a declared box costs to own.

  ## The comparison, and what it deliberately does not model

  Two recurring numbers, side by side:

  * **Diverted spend** — what the *fallback* actually charged for requests the
    local backend was too busy to take, normalized to a 30-day rate.
  * **One more node** — capital plus idle draw of another box of the same
    declared shape, per month.

  There is no queueing model here, for the same reason
  `Ixway.Observe.Displacement` has none. What *is* computed from recorded data
  is how many diverted requests faced a depth a doubled limit would have had
  room for — the row carries `inflight` and `limit` at the moment of the
  decision, so this is arithmetic rather than simulation. It is an **upper
  bound**: adding capacity changes arrival patterns, and a request that fitted
  under the counterfactual limit might still have queued behind work that no
  longer diverted.

  ## Two honesty terms

  **Diverted spend overstates what is avoidable.** Serving locally is not free
  — the amortized cost is exactly what the other column measures — so the
  saving from adding a node is the diverted spend *minus* what those requests
  would have cost on the new box, which this does not attempt to compute per
  request. The comparison is still the right one for a capacity decision,
  because the node's cost is on the other side of it already.

  ## Unverified against real diversions

  The real traffic observed so far contains **none** — every request went
  straight to the cloud backend — so the arithmetic here is tested and the
  assumption about the *shape* of a real diverted routing decision is not. If
  one lands in a form this query does not recognize, the report returns nothing,
  which is indistinguishable from "nothing diverted". Before trusting the
  number, check that a request known to have been served locally appears in it.

  **Legacy rows carry no depth.** Routing outcomes were `inspect/1` strings
  before they became structured maps, and those rows are on disk forever.
  They are counted as diversions — the string is unambiguous — and excluded
  from the absorbable figure, which is reported
  separately rather than quietly averaged in.
  """

  import Ecto.Query

  alias Ixway.Gateway.Registry
  alias Ixway.Observe.RequestRecord
  alias Ixway.Pricing.OnPrem
  alias Ixway.Repo

  @hours_per_month 730

  @type backend_row :: %{
          backend_id: String.t(),
          diverted_requests: non_neg_integer(),
          unstructured: non_neg_integer(),
          diverted_share: float() | nil,
          diverted_cost_usd: Decimal.t() | nil,
          diverted_monthly_usd: Decimal.t() | nil,
          absorbable_with_one_more: non_neg_integer(),
          node_monthly_usd: Decimal.t() | nil,
          pays_for_itself?: boolean() | nil
        }

  @type report :: %{
          from: DateTime.t(),
          to: DateTime.t(),
          requests: non_neg_integer(),
          backends: [backend_row()],
          measurable?: boolean()
        }

  @doc """
  The diversion-cost report for a window, one row per backend that diverted
  anything.

  A backend that diverted nothing is absent rather than listed at zero — the
  question is which boxes are short of capacity, and a page of zeroes buries
  the one that is.
  """
  @spec report(from :: DateTime.t(), to :: DateTime.t()) :: report()
  def report(%DateTime{} = from, %DateTime{} = to) do
    total = Repo.aggregate(scope(from, to), :count)
    hours = max(DateTime.diff(to, from, :second) / 3600, 1 / 60)

    backends =
      from
      |> diversions(to)
      |> Enum.group_by(& &1.backend_id)
      |> Enum.map(fn {backend_id, rows} -> summarize(backend_id, rows, total, hours) end)
      |> Enum.sort_by(&sortable(&1.diverted_monthly_usd), :desc)

    %{
      from: from,
      to: to,
      requests: total,
      backends: backends,
      measurable?: backends != []
    }
  end

  # One row per (request, diverted candidate). `jsonb_array_elements` over the
  # recorded attempts is what makes this readable at all — the decision was
  # written for replay fidelity, and this is the first thing to replay it.
  defp diversions(from, to) do
    Repo.all(
      from r in scope(from, to),
        cross_join:
          attempt in fragment(
            "jsonb_array_elements(coalesce(?->'attempts', '[]'::jsonb))",
            r.routing_decision
          ),
        where:
          fragment("?->'outcome'->>'kind'", attempt) in [
            "diverted",
            "diverted_slo",
            "engine_pressure"
          ] or
            fragment("?->>'outcome' LIKE '{:diverted%'", attempt),
        select: %{
          backend_id: fragment("?->'target'->>'backend'", attempt),
          inflight: fragment("(?->'outcome'->>'inflight')::int", attempt),
          limit: fragment("(?->'outcome'->>'limit')::int", attempt),
          cost_usd: r.cost_usd
        }
    )
  end

  defp summarize(backend_id, rows, total, hours) do
    structured = Enum.filter(rows, &(&1.inflight != nil and &1.limit != nil))
    row_count = length(rows)
    cost = decimal_sum(rows)
    monthly = monthly_rate(cost, hours)
    node_monthly = node_monthly_usd(backend_id)

    %{
      backend_id: backend_id,
      diverted_requests: row_count,
      unstructured: row_count - length(structured),
      diverted_share: share(row_count, total),
      diverted_cost_usd: cost,
      diverted_monthly_usd: monthly,
      # Recorded arithmetic, not simulation: this request faced `inflight`
      # against `limit`, and one more box of the same shape would have made
      # the limit `2 × limit`.
      absorbable_with_one_more: Enum.count(structured, &(&1.inflight < &1.limit * 2)),
      node_monthly_usd: node_monthly,
      pays_for_itself?: pays_for_itself?(monthly, node_monthly)
    }
  end

  defp node_monthly_usd(backend_id) do
    with backend when not is_nil(backend) <- find_backend(backend_id),
         {:ok, monthly} <- OnPrem.monthly_fixed_usd(backend.cost_model) do
      monthly
    else
      _undeclared -> nil
    end
  end

  defp find_backend(backend_id), do: Enum.find(Registry.backends(), &(&1.id == backend_id))

  # `nil` rather than `false` when either side is unknown. "We cannot tell" and
  # "no, keep diverting" are different answers, and rendering the first as the
  # second is how a capacity decision gets made on a number nobody computed.
  defp pays_for_itself?(nil, _node), do: nil
  defp pays_for_itself?(_diverted, nil), do: nil

  defp pays_for_itself?(%Decimal{} = diverted, %Decimal{} = node),
    do: Decimal.compare(diverted, node) == :gt

  defp monthly_rate(nil, _hours), do: nil

  defp monthly_rate(%Decimal{} = cost, hours) do
    cost |> Decimal.div(Decimal.from_float(hours)) |> Decimal.mult(@hours_per_month)
  end

  # Nil, not zero: a window whose diverted requests were all UNPRICED knows how
  # many were diverted and not what they cost.
  defp decimal_sum(rows) do
    rows
    |> Enum.map(& &1.cost_usd)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      values -> Enum.reduce(values, Decimal.new(0), &Decimal.add/2)
    end
  end

  defp share(_diverted, 0), do: nil
  defp share(diverted, total), do: diverted / total

  defp sortable(nil), do: -1.0
  defp sortable(%Decimal{} = value), do: Decimal.to_float(value)

  defp scope(from, to) do
    from r in RequestRecord,
      where: r.requested_at >= ^from and r.requested_at < ^to,
      where: not is_nil(r.routing_decision)
  end
end
