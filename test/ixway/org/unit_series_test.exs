defmodule Ixway.Org.UnitSeriesTest do
  @moduledoc """
  Spend by business unit over time: the series conserve to the ledger,
  Unattributed is never omitted, the floor hides rows and never money, and a
  grant sees only its own units.

  Over `Ixway.WorkforceCorpus`: Engineering › Platform holds $0.40 (four
  requests), one person is placed in no unit ($0.10), and two requests
  resolve to nobody ($0.20).
  """

  use Ixway.DataCase, async: false

  alias Ixway.Org
  alias Ixway.Org.UnitSeries
  alias Ixway.Query.Filter
  alias Ixway.WorkforceCorpus

  setup do
    corpus = WorkforceCorpus.seed()
    %{corpus: corpus, filter: window(:week)}
  end

  defp window(window),
    do: %{Filter.new(:requests) | time_range: %{window: window, from: nil, to: nil}}

  defp series(read, key), do: Enum.find(read.series, &(&1.key == key))

  defp total(%{total: total}), do: Decimal.to_string(total)

  test "units, Unplaced and Unattributed sum to the window's ledger total", %{
    corpus: c,
    filter: filter
  } do
    read = UnitSeries.read(filter)

    assert Enum.map(read.series, & &1.label) == ["Engineering", "Unplaced", "Unattributed"]
    assert total(series(read, :unattributed)) == "0.20"
    assert total(series(read, :unplaced)) == "0.10"
    # Platform is a sub-unit: its spend is in its top-level unit's series.
    assert [%{id: id} = engineering] = Enum.filter(read.series, &(&1.key == :unit))
    assert id == c.engineering.id
    assert total(engineering) == "0.40"

    ledger = Org.spend(filter).total
    assert Decimal.equal?(read.total, ledger.cost_usd)
    assert read.requests == ledger.requests
    assert read.requests == 7

    assert Decimal.equal?(read.total, Enum.reduce(read.series, 0, &Decimal.add(&1.total, &2)))
  end

  test "tokens ride beside cost: each series, point and the total conserve", %{filter: filter} do
    read = UnitSeries.read(filter)

    # 110 tokens (100 in + 10 out) a request, seven requests.
    assert read.tokens == 770
    assert series(read, :unattributed).tokens == 220
    assert series(read, :unplaced).tokens == 110
    assert series(read, :unit).tokens == 440
    assert Enum.sum_by(read.series, & &1.tokens) == read.tokens

    for s <- read.series do
      assert Enum.sum(Map.values(s.token_points)) == s.tokens
      assert Map.keys(s.token_points) |> Enum.sort() == Map.keys(s.points) |> Enum.sort()
    end
  end

  test "mixed-priced series retain unknown buckets, measured zero and idle zero", %{corpus: c} do
    filter = window(:day)
    mapping = Org.global_mapping()

    priced =
      filter
      |> Org.window_buckets()
      |> Enum.find(&(Org.resolve(&1.value, mapping) == {:principal, c.ann.id}))

    priced = %{
      priced
      | bucket_start: DateTime.from_unix!(div(DateTime.to_unix(priced.bucket_start), 3600) * 3600)
    }

    unknown_at = DateTime.add(priced.bucket_start, -3, :hour)
    zero_at = DateTime.add(priced.bucket_start, -2, :hour)
    idle_at = DateTime.add(priced.bucket_start, -1, :hour)

    unknown = %{
      priced
      | bucket_start: unknown_at,
        cost_usd: nil,
        unpriced: priced.requests,
        token_rows: 0,
        input_tokens: nil,
        total_input_tokens: nil,
        output_tokens: nil
    }

    zero = %{
      priced
      | bucket_start: zero_at,
        cost_usd: Decimal.new(0),
        unpriced: 0,
        input_tokens: 0,
        total_input_tokens: 0,
        output_tokens: 0
    }

    for floor <- [1, 2] do
      result = UnitSeries.read(filter, buckets: [priced, unknown, zero], floor: floor)
      target = if floor == 1, do: series(result, :unit), else: series(result, :folded)
      assert UnitSeries.point_value(target, unknown_at, :cost) == nil
      assert UnitSeries.point_value(target, unknown_at, :tokens) == nil
      assert Decimal.equal?(UnitSeries.point_value(target, zero_at, :cost), 0)
      assert UnitSeries.point_value(target, zero_at, :tokens) == 0
      assert Decimal.equal?(UnitSeries.point_value(target, idle_at, :cost), 0)
      assert UnitSeries.point_value(target, idle_at, :tokens) == 0

      assert Decimal.equal?(
               UnitSeries.point_value(target, priced.bucket_start, :cost),
               priced.cost_usd
             )
    end
  end

  test "tokens are Input (total input) plus output, never the providers' raw input meter",
       %{filter: filter} do
    # Each request read 50 more tokens from cache than the raw meter counts.
    cached = fn buckets ->
      Enum.map(buckets, fn b ->
        %{b | input_tokens: 100 * b.requests, total_input_tokens: 150 * b.requests}
      end)
    end

    read = UnitSeries.read(filter, buckets: cached.(Org.window_buckets(filter)))

    # 160 tokens (150 Input + 10 out) a request, seven requests.
    assert read.tokens == 1_120
    assert series(read, :unit).tokens == 640
    assert Enum.sum_by(read.series, & &1.tokens) == read.tokens
  end

  test "usage without its total input is unknown: its point, its series and the total",
       %{filter: filter, corpus: c} do
    mapping = Org.global_mapping()

    folded_hour = fn buckets ->
      Enum.map(buckets, fn b ->
        if Org.resolve(b.value, mapping) == {:principal, c.ann.id},
          do: %{b | total_input_tokens: nil},
          else: b
      end)
    end

    buckets = folded_hour.(Org.window_buckets(filter))
    read = UnitSeries.read(filter, buckets: buckets)

    assert read.tokens == nil
    assert series(read, :unit).tokens == nil
    # the other series are whole and keep their figures
    assert series(read, :unattributed).tokens == 220
    assert series(read, :unplaced).tokens == 110

    [at | _] =
      for b <- buckets,
          Org.resolve(b.value, mapping) == {:principal, c.ann.id},
          do: b.bucket_start

    at =
      case read.grain do
        :hour -> DateTime.from_unix!(div(DateTime.to_unix(at), 3600) * 3600)
        :day -> DateTime.new!(DateTime.to_date(at), ~T[00:00:00], "Etc/UTC")
      end

    assert UnitSeries.point_value(series(read, :unit), at, :tokens) == nil
    # the money is untouched
    assert total(read) == "0.70"
  end

  test "a bucket that recorded no usage has no tokens: unknown, never 0", %{filter: filter} do
    blind = fn buckets ->
      Enum.map(buckets, &%{&1 | token_rows: 0, input_tokens: nil, output_tokens: nil})
    end

    read = UnitSeries.read(filter, buckets: blind.(Org.window_buckets(filter)))

    assert read.tokens == nil
    assert Enum.all?(read.series, &(&1.tokens == nil and &1.token_points == %{}))
    # the money is untouched
    assert total(read) == "0.70"
  end

  test "the floor folds tokens exactly as it folds money", %{corpus: c, filter: filter} do
    read = UnitSeries.read(filter, floor: 4)

    refute Enum.any?(read.series, &(&1.key == :unit))
    folded = series(read, :folded)
    assert folded.tokens == 440
    assert Enum.sum(Map.values(folded.token_points)) == 440
    assert read.tokens == 770

    # a grant counts only its own population's tokens
    restricted = UnitSeries.read(filter, restrict: [c.platform.id])
    assert restricted.tokens == 330
  end

  test "every bucket of the axis is accounted for, per day over a week and per hour over a day",
       %{filter: filter} do
    week = UnitSeries.read(filter)
    assert week.grain == :day
    assert length(week.axis) in 7..9

    plotted =
      week.series
      |> Enum.flat_map(&Map.values(&1.points))
      |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

    assert Decimal.equal?(plotted, week.total)
    assert Enum.all?(Enum.flat_map(week.series, &Map.keys(&1.points)), &(&1 in week.axis))

    day = UnitSeries.read(window(:day))
    assert day.grain == :hour
    assert length(day.axis) in 24..26
  end

  test "no units configured: everyone attributed is one Unplaced series", %{filter: filter} do
    mapping = Org.global_mapping()
    bare = %{mapping | units: %{}, memberships: %{}}
    read = UnitSeries.read(filter, mapping: bare)

    refute read.configured?
    assert Enum.map(read.series, & &1.key) == [:unplaced, :unattributed]
    assert total(series(read, :unplaced)) == "0.50"
    assert total(series(read, :unattributed)) == "0.20"
    assert Decimal.equal?(read.total, Org.spend(filter).total.cost_usd)
  end

  test "the floor folds a small unit into a stated series; the money stays in the total", %{
    filter: filter
  } do
    read = UnitSeries.read(filter, floor: 4)

    refute Enum.any?(read.series, &(&1.key == :unit))
    assert total(series(read, :folded)) == "0.40"
    assert series(read, :folded).label == "Below the floor of 4"
    assert read.folded == %{units: 1, members: series(read, :folded).members, floor: 4}
    assert total(read) == "0.70"
    assert series(read, :unattributed)

    # Three people are active in Engineering: a floor of three keeps it.
    assert series(UnitSeries.read(filter, floor: 3), :unit)
  end

  test "a grant reads its own units: no Unplaced, no Unattributed, its own total", %{
    corpus: c,
    filter: filter
  } do
    read = UnitSeries.read(filter, restrict: [c.platform.id])

    assert Enum.map(read.series, & &1.label) == ["Platform"]
    # Ann and her agent, not Bob (in Engineering, above the grant).
    assert total(read) == "0.30"
    assert read.requests == 3

    both = UnitSeries.read(filter, restrict: [c.engineering.id, c.platform.id])
    assert Enum.map(both.series, & &1.label) == ["Engineering"]
    assert total(both) == "0.40"
  end

  test "adoption inputs: active people and members per unit, roster completeness", %{
    corpus: c,
    filter: filter
  } do
    engineering = filter |> UnitSeries.read() |> series(:unit)
    assert engineering.active == 3
    assert engineering.members == 3
    refute engineering.roster_complete?

    {:ok, _} = Org.update_unit(c.platform.id, %{roster_complete: true})
    {:ok, _} = Org.update_unit(c.engineering.id, %{roster_complete: true})
    assert (filter |> UnitSeries.read() |> series(:unit)).roster_complete?
  end

  test "an org level cut to a grant keeps the granted nodes and totals only them", %{
    corpus: c,
    filter: filter
  } do
    level = Org.spend(filter)
    assert level.scope == :org

    cut = Org.restrict_level(level, [c.engineering.id, c.platform.id])
    assert [%{unit: %{id: id}}] = cut.units
    assert id == c.engineering.id
    assert cut.principals == []
    assert cut.unattributed == nil
    assert Decimal.equal?(cut.total.cost_usd, Decimal.new("0.40"))
    assert cut.total.requests == 4

    # A grant of a sub-unit alone is that sub-unit's node, not its parent's.
    sub = Org.restrict_level(level, [c.platform.id])
    assert [%{unit: %{id: platform}}] = sub.units
    assert platform == c.platform.id
    assert sub.total.requests == 3

    # Other levels are returned as they are.
    unit_level = Org.spend(Filter.put(filter, {:org_unit, :eq, c.platform.id}))
    assert Org.restrict_level(unit_level, [c.platform.id]) == unit_level
  end

  test "previous-window deltas now state requests too", %{corpus: c, filter: filter} do
    ann = Filter.put(filter, {:principal, :eq, c.ann.id})
    level = Org.spend(ann)

    deltas =
      Org.deltas(ann, %{
        spend: level.total.cost_usd,
        requests: level.total.requests,
        sessions: 1,
        outputs: 0,
        waste: nil
      })

    assert %{current: 2, previous: previous, change: nil} = deltas.requests
    assert previous == 0 or is_nil(previous)

    assert Org.deltas(%{ann | time_range: %{window: :all, from: nil, to: nil}}, %{
             spend: nil,
             requests: 2,
             sessions: 0,
             outputs: 0,
             waste: nil
           }) == nil
  end
end
