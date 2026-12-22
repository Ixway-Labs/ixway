defmodule Ixway.Query.Honesty do
  @moduledoc """
  The honesty rules of Ixway.Query.Model.Surface, checked on a spec
  before it is planned. Each is a `Problem` with the path of the aggregate it
  concerns; none rewrites the spec.

  1. **Non-additive measures are never summed or stacked.** A `pie` (a sum
     of parts) over an aggregate that is not additive is refused, and so is
     asking a dashboard widget for a stacked or donut chart of one
     (`Ixway.Query.Viz`). A keyed `timeseries` is lines, not a stack, and is
     allowed; the presenter drops the series beyond the top five rather than
     summing them into `other`. An aggregate is additive when it is `count`,
     or `sum` of a measure whose additivity is not `:none`; an `avg`, a
     percentile and a ratio never are, whatever their measure.
  2. **One axis, one basis.** Money and tokens are the units two measures can
     share an axis or a total in. Two aggregates of the same such unit whose
     measures differ in basis (`cost_usd` settled beside `saving_usd`
     counterfactual) are refused: they would be added or charted together as
     if they were one account. Counts, latencies and ratios carry their own
     unit and are not compared; non-additive measures never share a total.
  3. **A partition is only a share of its parent.** A `sum` of a measure that
     is part of a parent (`replay_overpay_usd` of `cost_usd`) must come with
     the parent's `sum` in the same spec, so the answer carries both halves of
     the share. A partition's parent being in the spec is the one pairing
     rule 2 allows across bases.
  4. **A unit depth folds, so it must conserve.** `unit_depth` folds unit rows
     into their ancestors by adding, which only `count` and `sum` survive.

  Nothing here reads the database: it is a function of the spec and the
  published model.
  """

  alias Ixway.Query.{Model, Problem, Spec}
  alias Ixway.Query.Model.Surface

  @shared_axis_units [:usd, :tokens]

  @type fact :: %{
          path: String.t(),
          as: String.t(),
          agg: atom(),
          measure: atom() | nil,
          unit: atom(),
          basis: Surface.Measure.basis(),
          additivity: Surface.Measure.additivity(),
          parent: atom() | nil,
          summable?: boolean()
        }

  @doc "`:ok`, or every honesty problem the spec has."
  @spec check(spec :: Spec.t()) :: :ok | {:error, [Problem.t()]}
  def check(%Spec{aggregate: aggregate} = spec) do
    facts = aggregate |> Enum.with_index() |> Enum.map(&fact(spec.from, &1))

    case stacked(spec, facts) ++ mixed(facts) ++ partitions(facts) ++ depth(spec, facts) do
      [] -> :ok
      problems -> {:error, problems}
    end
  end

  @doc """
  What an aggregate is an account of and whether it sums: the measure's own
  basis and additivity for a `sum`, a count's for `count`, and no additivity
  for any other aggregation.
  """
  @spec fact(entity :: atom(), {Spec.aggregate(), non_neg_integer()}) :: fact()
  def fact(entity, {%{agg: :count, as: as}, i}) do
    %{basis: basis, additivity: additivity} = Surface.count_basis(entity)

    %{
      path: "aggregate[#{i}]",
      as: as,
      agg: :count,
      measure: nil,
      unit: :count,
      basis: basis,
      additivity: additivity,
      parent: nil,
      summable?: true
    }
  end

  def fact(entity, {%{agg: agg, measure: name, as: as}, i}) do
    m = Model.measure(entity, name)

    %{
      path: "aggregate[#{i}]",
      as: as,
      agg: agg,
      measure: name,
      unit: m.unit,
      basis: m.basis,
      additivity: m.additivity,
      parent: m.parent,
      summable?: agg == :sum and m.additivity != :none
    }
  end

  ## 1 — nothing non-additive is summed or stacked

  defp stacked(%Spec{shape: :pie}, [first | _]), do: refuse_unsummable([first])

  defp stacked(_spec, _facts), do: []

  defp refuse_unsummable(facts) do
    for %{summable?: false, agg: agg} = f <- facts, agg != :count do
      Problem.new(
        f.path,
        "#{f.as} is #{describe(f)} and cannot be summed or stacked; " <>
          "chart it as a line or a bar, or aggregate a sum of an additive measure"
      )
    end
  end

  defp describe(%{agg: agg, additivity: :none, measure: m}) when agg != :sum,
    do: "a non-additive #{agg} of #{m}"

  defp describe(%{measure: m}), do: "#{m}, a non-additive measure"

  ## 2 — one axis, one basis

  defp mixed(facts) do
    facts
    |> Enum.filter(&(&1.unit in @shared_axis_units and &1.basis != :non_additive))
    |> Enum.reject(&paired_with_parent?(&1, facts))
    |> Enum.group_by(& &1.unit)
    |> Enum.flat_map(fn {unit, group} ->
      case group |> Enum.map(& &1.basis) |> Enum.uniq() do
        [_one] ->
          []

        bases ->
          [conflict(unit, hd(group), group, bases)]
      end
    end)
  end

  defp conflict(unit, first, group, bases) do
    other = Enum.find(group, &(&1.basis != first.basis))

    Problem.new(
      other.path,
      "#{first.as} (#{first.basis}) and #{other.as} (#{other.basis}) are different bases " <>
        "in #{unit}: #{Enum.join(bases, ", ")}. They cannot share an axis or a total; run them as separate queries"
    )
  end

  # A partition travels with its parent: that is the share, not a mix.
  defp paired_with_parent?(%{basis: :partition, parent: parent}, facts) when not is_nil(parent),
    do: Enum.any?(facts, &(&1.measure == parent and &1.agg == :sum))

  defp paired_with_parent?(_fact, _facts), do: false

  ## 3 — a partition is a share of its parent

  defp partitions(facts) do
    for %{agg: :sum, additivity: :share_of_parent, parent: parent} = f <- facts,
        not is_nil(parent),
        not Enum.any?(facts, &(&1.measure == parent and &1.agg == :sum)) do
      Problem.new(
        f.path,
        "#{f.measure} is part of #{parent} and only reads as a share of it; " <>
          "also aggregate sum #{parent}"
      )
    end
  end

  ## 4 — the unit fold conserves

  defp depth(%Spec{unit_depth: nil}, _facts), do: []

  defp depth(%Spec{unit_depth: _depth}, facts) do
    for %{agg: agg} = f <- facts, agg not in [:count, :sum] do
      Problem.new(
        "unit_depth",
        "unit_depth folds units by adding their rows; #{f.as} (#{agg}) does not add. " <>
          "Use count and sum, or drop unit_depth"
      )
    end
  end
end
