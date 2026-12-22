defmodule Ixway.Org.UnitSeries do
  @moduledoc """
  Spend by business unit over time: the Overview's lead.

  Built from the `identity` dimension of `spend_rollups` folded in memory the
  way `Ixway.Org.spend/2` folds it: each hour bucket resolves to a principal,
  the principal to the unit it was in *at that hour*, and the unit to its
  top-level ancestor. Nothing scans the raw ledger beyond the one partial
  edge hour `Ixway.Observe.Spend.buckets/2` already reads.

  Every bucket lands in exactly one series, so the series sum to the window's
  ledger total:

    * one series per top-level unit (or per granted root, see `:restrict`);
    * *Unplaced* — a principal in no unit at that hour;
    * *Unattributed* — an identity nobody claims. Never omitted.

  The aggregation floor hides rows, never money: a unit with fewer
  active members than `:floor` is merged into one stated *Below the floor*
  series, whose money is still in the total.

  Each series carries the same figures in tokens — Input (total input,
  `total_input_tokens`, see "Token figures" in `Ixway.Observe.Rollups`) plus
  output — as `token_points` and `tokens`, placed, folded and gated exactly
  as the money is. A bucket with no usage recorded adds nothing, so a point
  or a total no bucket knew reads nil: unknown, never 0. A bucket that
  recorded usage but not its total input (an hour folded before the rollups
  kept it) makes its point, its series' total and the overall total nil
  too: a partial sum is never shown as a total.

  `:restrict` is a unit-scoped reader's grant (ADR-0215): only buckets whose
  unit is inside it are counted, and there is neither *Unplaced* nor
  *Unattributed*, so the total is the reader's population.
  """

  alias Ixway.Org
  alias Ixway.Org.{Mapping, Unit}
  alias Ixway.Query.Filter

  @type key :: :unit | :unplaced | :unattributed | :folded

  @type series :: %{
          key: key(),
          id: Ecto.UUID.t() | nil,
          label: String.t(),
          kind: String.t() | nil,
          points: %{DateTime.t() => Decimal.t()},
          request_points: %{DateTime.t() => non_neg_integer()},
          priced_points: %{DateTime.t() => non_neg_integer()},
          total: Decimal.t(),
          token_points: %{DateTime.t() => non_neg_integer()},
          tokens: non_neg_integer() | nil,
          requests: non_neg_integer(),
          unpriced: non_neg_integer(),
          active: non_neg_integer(),
          members: non_neg_integer() | nil,
          roster_complete?: boolean()
        }

  @type t :: %{
          grain: :hour | :day,
          axis: [DateTime.t()],
          series: [series()],
          total: Decimal.t(),
          tokens: non_neg_integer() | nil,
          requests: non_neg_integer(),
          unpriced: non_neg_integer(),
          configured?: boolean(),
          folded: %{units: pos_integer(), members: non_neg_integer(), floor: pos_integer()} | nil
        }

  @doc """
  The series over the filter's window.

  Options: `:mapping`, `:buckets` (preloaded, like `Org.spend/2`), `:restrict`
  (a list of unit ids, nil for the whole org), `:floor` (the gate's
  `min_group_size`, default 1), `:now`.
  """
  @spec read(Filter.t(), opts :: keyword()) :: t()
  def read(%Filter{} = filter, opts \\ []) do
    mapping = Keyword.get_lazy(opts, :mapping, &Org.global_mapping/0)
    buckets = Keyword.get_lazy(opts, :buckets, fn -> Org.window_buckets(filter) end)
    restrict = Keyword.get(opts, :restrict)
    floor = Keyword.get(opts, :floor, 1)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    grain = grain(filter, now)
    roots = roots(mapping, restrict)

    folded =
      buckets
      |> Enum.reduce(%{}, &place(&1, &2, mapping, roots, restrict, grain))
      |> Enum.map(&finish(&1, mapping))
      |> fold_floor(floor)

    {series, floor_note} = folded
    series = Enum.sort_by(series, &order/1)

    %{
      grain: grain,
      axis: axis(filter, buckets, grain, now),
      series: Enum.map(series, &known_tokens/1),
      total: sum(series, & &1.total),
      tokens: series |> Enum.map(& &1.tokens) |> add_tokens() |> known(),
      requests: Enum.sum_by(series, & &1.requests),
      unpriced: Enum.sum_by(series, & &1.unpriced),
      configured?: map_size(mapping.units) > 0,
      folded: floor_note
    }
  end

  @doc "A plotted bucket: idle is zero; traffic without the selected meter stays unknown."
  @spec point_value(series :: series(), at :: DateTime.t(), measure :: :cost | :tokens) ::
          Decimal.t() | non_neg_integer() | nil
  def point_value(series, at, :cost) do
    if Map.get(series.request_points, at, 0) > 0 and Map.get(series.priced_points, at, 0) == 0,
      do: nil,
      else: Map.get(series.points, at, Decimal.new(0))
  end

  def point_value(series, at, :tokens) do
    if Map.get(series.request_points, at, 0) > 0, do: Map.get(series.token_points, at), else: 0
  end

  ## Placing a bucket

  defp place(bucket, acc, mapping, roots, restrict, grain) do
    case target(bucket, mapping, roots, restrict) do
      nil ->
        acc

      {key, root, principal} ->
        at = truncate(bucket.bucket_start, grain)
        cost = decimal(bucket.cost_usd)
        requests = int(bucket.requests)
        tokens = bucket_tokens(bucket)

        entry =
          Map.get(acc, key, %{
            key: key,
            root: root,
            points: %{},
            request_points: %{},
            priced_points: %{},
            total: Decimal.new(0),
            token_points: %{},
            tokens: nil,
            requests: 0,
            unpriced: 0,
            principals: MapSet.new()
          })

        principals =
          if principal && requests > 0,
            do: MapSet.put(entry.principals, principal),
            else: entry.principals

        entry = %{
          entry
          | points: Map.update(entry.points, at, cost, &Decimal.add(&1, cost)),
            request_points: Map.update(entry.request_points, at, requests, &(&1 + requests)),
            priced_points:
              Map.update(
                entry.priced_points,
                at,
                requests - int(bucket.unpriced),
                &(&1 + requests - int(bucket.unpriced))
              ),
            total: Decimal.add(entry.total, cost),
            token_points: add_token_point(entry.token_points, at, tokens),
            tokens: add_tokens([entry.tokens, tokens]),
            requests: entry.requests + requests,
            unpriced: entry.unpriced + int(bucket.unpriced),
            principals: principals
        }

        Map.put(acc, key, entry)
    end
  end

  # `{series key, root unit, principal}` or nil when the bucket is outside a
  # unit-scoped reader's population.
  defp target(bucket, mapping, roots, restrict) do
    case Org.resolve(bucket.value, mapping) do
      {:principal, id} -> place_principal(id, bucket, mapping, roots, restrict)
      _unattributed -> if restrict, do: nil, else: {:unattributed, nil, nil}
    end
  end

  defp place_principal(id, bucket, mapping, roots, restrict) do
    unit = Org.unit_at(mapping, id, bucket.bucket_start)

    case unit && root_of(unit, roots) do
      %Unit{} = root -> {{:unit, root.id}, root, id}
      _unplaced_or_outside -> if restrict, do: nil, else: {:unplaced, nil, id}
    end
  end

  defp root_of(unit, roots) do
    Enum.find(roots, fn root ->
      root.id == unit.id or
        (root.project_id == unit.project_id and String.starts_with?(unit.path, root.path <> "/"))
    end)
  end

  # The units a series is drawn for: parentless units, or the granted roots.
  defp roots(%Mapping{units: units}, nil) do
    units
    |> Map.values()
    |> Enum.reject(&Map.has_key?(units, &1.parent_id))
    |> Enum.sort_by(& &1.path)
  end

  defp roots(mapping, restrict), do: granted_roots(mapping, restrict)

  @doc """
  The outermost units of a grant: those of `unit_ids` with no other member
  of the list above them. A grant already carries its descendants
  (`Ixway.Access.read_population/1`); this names where each branch starts.
  """
  @spec granted_roots(Mapping.t(), unit_ids :: [Ecto.UUID.t()]) :: [Unit.t()]
  def granted_roots(%Mapping{units: units}, unit_ids) do
    granted = Enum.flat_map(unit_ids, &List.wrap(Map.get(units, &1)))

    granted
    |> Enum.reject(fn unit ->
      Enum.any?(granted, &(&1.id != unit.id and under?(unit, &1)))
    end)
    |> Enum.sort_by(& &1.path)
  end

  defp under?(unit, root),
    do: root.project_id == unit.project_id and String.starts_with?(unit.path, root.path <> "/")

  ## Finishing a series

  defp finish({_key, entry}, mapping) do
    base = %{
      key: entry_key(entry.key),
      id: nil,
      label: nil,
      kind: nil,
      points: entry.points,
      request_points: entry.request_points,
      priced_points: entry.priced_points,
      total: entry.total,
      token_points: entry.token_points,
      tokens: entry.tokens,
      requests: entry.requests,
      unpriced: entry.unpriced,
      active: MapSet.size(entry.principals),
      members: nil,
      roster_complete?: false,
      principals: entry.principals
    }

    case entry.key do
      {:unit, _id} -> unit_series(base, entry.root, mapping)
      :unplaced -> %{base | label: "Unplaced"}
      :unattributed -> %{base | label: "Unattributed"}
    end
  end

  defp entry_key({:unit, _id}), do: :unit
  defp entry_key(key), do: key

  defp unit_series(base, root, mapping) do
    subtree = subtree_ids(root, mapping)
    now = DateTime.utc_now()

    members =
      Enum.count(mapping.principals, fn {id, principal} ->
        with "active" <- principal.status,
             %Unit{id: unit_id} <- Org.unit_at(mapping, id, now) do
          MapSet.member?(subtree, unit_id)
        else
          _not_a_member -> false
        end
      end)

    %{
      base
      | id: root.id,
        label: root.name,
        kind: root.kind,
        members: members,
        roster_complete?:
          Enum.all?(subtree, fn id -> Map.fetch!(mapping.units, id).roster_complete end)
    }
  end

  defp subtree_ids(root, mapping) do
    for {id, unit} <- mapping.units,
        root.id == id or under?(unit, root),
        into: MapSet.new(),
        do: id
  end

  # Units under the floor become one stated series. Money moves, never goes.
  defp fold_floor(list, floor) when floor <= 1 do
    {Enum.map(list, &Map.delete(&1, :principals)), nil}
  end

  defp fold_floor(list, floor) do
    {under, kept} =
      Enum.split_with(list, &(&1.key == :unit and &1.active < floor))

    kept = Enum.map(kept, &Map.delete(&1, :principals))

    case under do
      [] ->
        {kept, nil}

      under ->
        members = Enum.sum_by(under, &(&1.members || 0))

        folded = %{
          key: :folded,
          id: nil,
          label: "Below the floor of #{floor}",
          kind: nil,
          points: merge_points(under),
          request_points: merge_counters(under, :request_points),
          priced_points: merge_counters(under, :priced_points),
          total: sum(under, & &1.total),
          token_points: merge_token_points(under),
          tokens: add_tokens(Enum.map(under, & &1.tokens)),
          requests: Enum.sum_by(under, & &1.requests),
          unpriced: Enum.sum_by(under, & &1.unpriced),
          active: Enum.sum_by(under, & &1.active),
          members: members,
          roster_complete?: false
        }

        {kept ++ [folded], %{units: length(under), members: members, floor: floor}}
    end
  end

  defp merge_points(series) do
    Enum.reduce(series, %{}, fn s, acc ->
      Map.merge(acc, s.points, fn _at, a, b -> Decimal.add(a, b) end)
    end)
  end

  defp merge_counters(series, field) do
    Enum.reduce(series, %{}, fn s, acc ->
      Map.merge(acc, Map.fetch!(s, field), fn _at, a, b -> a + b end)
    end)
  end

  defp merge_token_points(series) do
    Enum.reduce(series, %{}, fn s, acc ->
      Map.merge(acc, s.token_points, fn _at, a, b -> combine(a, b) end)
    end)
  end

  # Units by spend, then the remainders in a fixed order.
  defp order(%{key: :unit, total: total}), do: {0, Decimal.negate(total) |> Decimal.to_float()}
  defp order(%{key: :folded}), do: {1, 0}
  defp order(%{key: :unplaced}), do: {2, 0}
  defp order(%{key: :unattributed}), do: {3, 0}

  ## The axis

  # A day or an hour is read per hour; anything wider per day.
  defp grain(%Filter{time_range: %{window: window}}, _now) when window in [:hour, :day],
    do: :hour

  defp grain(%Filter{} = filter, now) do
    case Filter.time_bounds(filter, now) do
      {%DateTime{} = from, to} ->
        if DateTime.diff(to || now, from, :hour) <= 48, do: :hour, else: :day

      _unbounded ->
        :day
    end
  end

  defp axis(filter, buckets, grain, now) do
    {from, to} = Filter.time_bounds(filter, now)
    first = from || buckets |> Enum.map(& &1.bucket_start) |> Enum.min(DateTime, fn -> now end)
    steps = steps(truncate(first, grain), truncate(to || now, grain), grain)
    steps
  end

  defp steps(from, to, grain) do
    step = if grain == :hour, do: 3600, else: 86_400

    Stream.iterate(from, &DateTime.add(&1, step, :second))
    |> Enum.take_while(&(DateTime.compare(&1, to) != :gt))
  end

  defp truncate(%DateTime{} = at, :hour),
    do: %{at | minute: 0, second: 0, microsecond: {0, 0}}

  defp truncate(%DateTime{} = at, :day),
    do: DateTime.new!(DateTime.to_date(at), ~T[00:00:00], "Etc/UTC")

  ## Numbers

  defp sum(list, fun),
    do: Enum.reduce(list, Decimal.new(0), &Decimal.add(fun.(&1), &2))

  # A bucket's Input plus output: nil when no request in it recorded usage,
  # `:unknown` when usage was recorded but not its total input.
  defp bucket_tokens(bucket) do
    cond do
      int(Map.get(bucket, :token_rows)) == 0 -> nil
      is_nil(Map.get(bucket, :total_input_tokens)) -> :unknown
      true -> int(bucket.total_input_tokens) + int(bucket.output_tokens)
    end
  end

  defp add_token_point(points, _at, nil), do: points

  defp add_token_point(points, at, tokens),
    do: Map.update(points, at, tokens, &combine(&1, tokens))

  # Figures add; nothing recorded adds nothing; an unknown makes the sum unknown.
  defp add_tokens(list), do: Enum.reduce(list, nil, &combine/2)

  defp combine(nil, b), do: b
  defp combine(a, nil), do: a
  defp combine(:unknown, _b), do: :unknown
  defp combine(_a, :unknown), do: :unknown
  defp combine(a, b), do: a + b

  # What a reader receives: an unknown point is absent (`point_value/3` reads
  # it as nil beside requests) and an unknown total is nil.
  defp known_tokens(series),
    do: %{
      series
      | token_points: Map.reject(series.token_points, &match?({_at, :unknown}, &1)),
        tokens: known(series.tokens)
    }

  defp known(:unknown), do: nil
  defp known(tokens), do: tokens

  defp decimal(nil), do: Decimal.new(0)
  defp decimal(%Decimal{} = value), do: value
  defp decimal(value) when is_integer(value), do: Decimal.new(value)

  defp int(nil), do: 0
  defp int(value) when is_integer(value), do: value
  defp int(%Decimal{} = value), do: Decimal.to_integer(value)
end
