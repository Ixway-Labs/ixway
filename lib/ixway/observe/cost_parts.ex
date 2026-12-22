defmodule Ixway.Observe.CostParts do
  @moduledoc """
  The parts of a priced total that no price declared (ADR-0300), counted
  beside the total so every surface can label them.

  A request with no declared price is costed by the operator's pricing
  policy (`Ixway.Pricing.UndeclaredPrice`): left unpriced, priced at $0.00,
  or estimated at an API list price. The last two are priced, so they sit in
  every `cost_usd` sum. These counters keep them visible there:

    * `estimated_rows` and `estimated_cost_usd`: priced requests whose basis
      is `estimated_api_equivalent`. The amount is an estimate, never an
      invoice, and every total that includes it says how much of it is
      estimated.
    * `policy_zero_rows`: priced requests at $0.00 because no price was
      declared, either by the `zero` policy (`policy_zero`) or, before that
      policy existed, by the local-token default (provenance
      `local_default`). They add nothing to a total but are not declared
      prices, so a total says how many requests it counts that way.

  A total therefore reads as declared spend plus a labelled estimate, and
  `declared_usd/2` is the part priced by a declared rate.

  The same definition is spelled three ways, kept together here so the
  writer's fold, the rebuild SQL and the raw edge-hour reads cannot
  disagree: `fold/1` over ledger rows, `rollup_columns_sql/0` for the
  rebuild, and `edge_select/0` for `select_merge/2` over a query whose
  request binding is named `:request`.
  """

  import Ecto.Query

  @estimated "estimated_api_equivalent"
  @policy_zero "policy_zero"
  @legacy_zero "local_default"

  @type part :: :unpriced | :estimated | :policy_zero | :declared

  @type counters :: %{
          estimated_rows: non_neg_integer(),
          estimated_cost_usd: Decimal.t(),
          policy_zero_rows: non_neg_integer()
        }

  @doc "The counter columns, in the order `rollup_columns_sql/0` selects them."
  @spec columns() :: [atom()]
  def columns, do: ~w(estimated_rows estimated_cost_usd policy_zero_rows)a

  @doc """
  Which part of a total a settled row belongs to. Reads the stored row only,
  so a later change of policy never moves a settled request.
  """
  @spec part(row :: map()) :: part()
  def part(row) do
    cond do
      Map.get(row, :unpriced) != false or is_nil(Map.get(row, :cost_usd)) -> :unpriced
      Map.get(row, :cost_basis) == @estimated -> :estimated
      Map.get(row, :cost_basis) == @policy_zero -> :policy_zero
      Map.get(row, :cost_provenance) == @legacy_zero -> :policy_zero
      true -> :declared
    end
  end

  @doc "The counters for a set of ledger rows, as the writer folds a batch."
  @spec fold(rows :: [map()]) :: counters()
  def fold(rows), do: Enum.reduce(rows, zero(), &add_row(&2, &1))

  @doc "Counters with nothing counted."
  @spec zero() :: counters()
  def zero, do: %{estimated_rows: 0, estimated_cost_usd: Decimal.new(0), policy_zero_rows: 0}

  @doc """
  Adds one settled row (a ledger row or a tail broadcast, whose amount may be
  a string) to the counters in `acc`, a map that may not carry them yet.
  """
  @spec add_row(acc :: map(), row :: map()) :: map()
  def add_row(acc, row) do
    acc = Map.merge(zero(), acc, fn _key, zero, value -> value || zero end)

    case part(row) do
      :estimated ->
        %{
          acc
          | estimated_rows: acc.estimated_rows + 1,
            estimated_cost_usd: Decimal.add(acc.estimated_cost_usd, decimal(row.cost_usd))
        }

      :policy_zero ->
        %{acc | policy_zero_rows: acc.policy_zero_rows + 1}

      _declared_or_unpriced ->
        acc
    end
  end

  @doc """
  The counters as SQL aggregates over `gateway_requests`, in `columns/0`
  order, for a rebuild or backfill that groups raw rows. A constant.
  """
  @spec rollup_columns_sql() :: String.t()
  def rollup_columns_sql do
    estimated = "NOT unpriced AND cost_usd IS NOT NULL AND cost_basis = '#{@estimated}'"

    policy_zero =
      "NOT unpriced AND cost_usd IS NOT NULL AND cost_basis IS DISTINCT FROM '#{@estimated}' " <>
        "AND (cost_basis = '#{@policy_zero}' OR cost_provenance = '#{@legacy_zero}')"

    """
    count(id) FILTER (WHERE #{estimated}),
    COALESCE(sum(cost_usd) FILTER (WHERE #{estimated}), 0),
    count(id) FILTER (WHERE #{policy_zero})
    """
  end

  @doc """
  The counters as aggregates over a raw query's `:request` binding, for
  `select_merge(query, ^CostParts.edge_select())`. Ecto takes a dynamic only
  in a map interpolated at the root of a select.
  """
  @spec edge_select() :: %{atom() => Ecto.Query.dynamic_expr()}
  def edge_select do
    estimated =
      dynamic(
        [request: r],
        not r.unpriced and not is_nil(r.cost_usd) and r.cost_basis == ^@estimated
      )

    policy_zero =
      dynamic(
        [request: r],
        not r.unpriced and not is_nil(r.cost_usd) and
          (is_nil(r.cost_basis) or r.cost_basis != ^@estimated) and
          (r.cost_basis == ^@policy_zero or r.cost_provenance == ^@legacy_zero)
      )

    %{
      estimated_rows: dynamic([request: r], filter(count(r.id), ^estimated)),
      estimated_cost_usd: dynamic([request: r], filter(sum(r.cost_usd), ^estimated)),
      policy_zero_rows: dynamic([request: r], filter(count(r.id), ^policy_zero))
    }
  end

  @doc """
  Sums counters read back from buckets and edge rows. Missing or nil fields
  read as nothing counted, which is what a bucket written before the
  counters existed holds.
  """
  @spec sum(groups :: [map()]) :: counters()
  def sum(groups) do
    Enum.reduce(groups, zero(), fn group, acc ->
      %{
        estimated_rows: acc.estimated_rows + int(Map.get(group, :estimated_rows)),
        estimated_cost_usd:
          Decimal.add(acc.estimated_cost_usd, decimal(Map.get(group, :estimated_cost_usd))),
        policy_zero_rows: acc.policy_zero_rows + int(Map.get(group, :policy_zero_rows))
      }
    end)
  end

  @doc """
  The labelled parts of a read total: the estimated amount (nil when no
  estimated request contributed, so nothing renders) and the count of
  requests at $0.00 because no price was declared.
  """
  @spec labels(counters :: map()) :: %{
          estimated_usd: Decimal.t() | nil,
          policy_zero: non_neg_integer()
        }
  def labels(counters) do
    %{
      estimated_usd:
        if(int(Map.get(counters, :estimated_rows)) > 0,
          do: decimal(Map.get(counters, :estimated_cost_usd)),
          else: nil
        ),
      policy_zero: int(Map.get(counters, :policy_zero_rows))
    }
  end

  @doc """
  The part of `total` priced by declared rates: the total less its estimate.
  Nil stays nil: a window with nothing priced has no declared part either.
  """
  @spec declared_usd(total :: Decimal.t() | nil, estimated :: Decimal.t() | nil) ::
          Decimal.t() | nil
  def declared_usd(nil, _estimated), do: nil
  def declared_usd(total, nil), do: total
  def declared_usd(total, estimated), do: Decimal.sub(total, estimated)

  defp int(nil), do: 0
  defp int(value) when is_integer(value), do: value
  defp int(%Decimal{} = value), do: Decimal.to_integer(value)

  defp decimal(nil), do: Decimal.new(0)
  defp decimal(%Decimal{} = value), do: value
  defp decimal(value) when is_binary(value), do: Decimal.new(value)
  defp decimal(value) when is_integer(value), do: Decimal.new(value)
  defp decimal(value) when is_float(value), do: Decimal.from_float(value)
end
