defmodule Ixway.Org.SpendShare do
  @moduledoc """
  Period spend distributions for Overview. Every reader applies the full
  request filter before grouping. Identity attribution uses the same mapping
  and historical unit placement as People; the gate folds money rather than
  dropping it. Values remain unknown when no request in a part was priced.

  The calling page owns current aggregate/people admission and pins unit
  grants before reading, as it does for the other organization reports.
  """

  import Ecto.Query

  alias Ixway.Observe.Extract.Insights
  alias Ixway.Observe.{RequestRecord, Slice, Spend}
  alias Ixway.Org
  alias Ixway.Org.Gate
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @unattributed "Unattributed"

  @doc """
  Spend parts under a request filter, including unpriced coverage.

  A people or unit part carries `kind: :unattributed` for the spend nobody
  claims; it is always the last part, however the rest rank. The people read
  folds anyone past the top ten into a separate `kind: :other` part.
  """
  @spec read(filter :: Filter.t(), by :: :model | :unit | :people | :work, gate :: Gate.t()) :: [
          map()
        ]
  def read(filter, :model, _gate) do
    filter
    |> Slice.read(figures: [:models])
    |> Map.fetch!(:models)
    |> Enum.group_by(& &1.model)
    |> Enum.map(fn {model, rows} -> part(model || "Unknown", rows, {:model, model}) end)
    |> rank()
  end

  def read(filter, :work, _gate) do
    filter
    |> Org.activity()
    |> Enum.map(&part(&1.activity, [&1], {:activity, &1.activity}))
    |> rank()
  end

  def read(filter, by, gate) when by in [:unit, :people] do
    mapping = Org.global_mapping()

    filter
    |> identity_rows()
    |> Enum.group_by(&place(&1, mapping, by, gate, filter))
    |> Enum.map(fn {{label, target}, rows} ->
      part(label, rows, target)
      |> Map.put(:kind, if(label == @unattributed and is_nil(target), do: :unattributed))
      |> Map.put(
        :members,
        rows
        |> Enum.map(&principal_id(&1, mapping))
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> length()
      )
    end)
    |> fold_units(gate, by)
    |> rank()
    |> top_people(by)
  end

  @doc "Hourly spend series using the same scoped placement and disclosure rules as the parts."
  @spec trend(Filter.t(), :model | :unit | :people | :work, Gate.t()) :: map()
  def trend(filter, by, gate) do
    mapping = if by in [:unit, :people], do: Org.global_mapping(), else: nil

    placed = trend_placements(filter, by, gate, mapping)

    {grain, step} = trend_grain(filter, placed)

    placed =
      Enum.map(placed, fn {target, row} ->
        at =
          DateTime.add(row.at, -rem(DateTime.to_unix(row.at), step), :second)
          |> DateTime.truncate(:second)

        {target, %{row | at: at}}
      end)

    parts =
      placed
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {{label, target}, group} ->
        %{
          label: label,
          target: target,
          kind: if(label == @unattributed and is_nil(target), do: :unattributed),
          value: sum_known(Enum.map(group, & &1.cost_usd)),
          requests: Enum.sum_by(group, & &1.requests),
          unpriced: Enum.sum_by(group, & &1.unpriced),
          members:
            group
            |> Enum.map(&principal_id(&1, mapping))
            |> Enum.reject(&is_nil/1)
            |> Enum.uniq()
            |> length()
        }
      end)
      |> fold_units(gate, by)
      |> rank()
      |> top_people(by)

    visible = MapSet.new(Enum.map(parts, &{&1.label, &1.target}))

    remainder =
      Enum.find(parts, &(&1.label in ["Units below group floor", "Other people"]))

    placed =
      Enum.map(placed, fn {target, row} ->
        if MapSet.member?(visible, target), do: {target, row}, else: {{remainder.label, nil}, row}
      end)

    axis = trend_axis(filter, placed, step)

    series =
      Enum.map(parts, fn part ->
        group =
          for {{label, target}, row} <- placed,
              label == part.label and target == part.target,
              do: row

        points =
          group
          |> Enum.group_by(& &1.at)
          |> Map.new(fn {at, group} -> {at, sum_known(Enum.map(group, & &1.cost_usd))} end)

        Map.merge(part, %{points: points})
      end)

    %{axis: axis, series: series, grain: grain, step_days: div(step, 86_400)}
  end

  @typedoc "One bin of `totals/2`: its start, its priced spend and its request counts."
  @type total_bucket :: %{
          at: DateTime.t(),
          cost_usd: Decimal.t() | nil,
          requests: non_neg_integer(),
          unpriced: non_neg_integer()
        }

  @doc """
  The filter's spend per bin, undivided: the bins, grain and step `trend/3`
  uses (hourly up to two days, daily beyond, wider days past 96 of them),
  summed over every request the filter admits.

  A bin with no requests is a measured `$0` (`cost_usd` zero, `requests`
  0); a bin whose requests were all unpriced is `nil`, never zero; a bin
  with some unpriced requests carries its priced sum and their count in
  `unpriced`. `opts[:telemetry_options]` tags the ledger read for callers
  that guard their page against unmarked ledger aggregates.
  """
  @spec totals(filter :: Filter.t(), opts :: [telemetry_options: keyword()]) :: %{
          axis: [DateTime.t()],
          buckets: [total_bucket()],
          grain: :hour | :day,
          step_days: non_neg_integer()
        }
  def totals(%Filter{} = filter, opts \\ []) do
    placed =
      filter
      |> trend_model_rows(Keyword.take(opts, [:telemetry_options]))
      |> Enum.map(&{:total, &1})

    {grain, step} = trend_grain(filter, placed)

    binned =
      Enum.group_by(
        placed,
        fn {_total, row} ->
          row.at
          |> DateTime.add(-rem(DateTime.to_unix(row.at), step), :second)
          |> DateTime.truncate(:second)
        end,
        &elem(&1, 1)
      )

    axis = trend_axis(filter, placed, step)

    buckets =
      for at <- axis do
        rows = Map.get(binned, at, [])
        requests = Enum.sum_by(rows, & &1.requests)
        cost = if rows == [], do: Decimal.new(0), else: sum_known(Enum.map(rows, & &1.cost_usd))
        %{at: at, cost_usd: cost, requests: requests, unpriced: Enum.sum_by(rows, & &1.unpriced)}
      end

    %{axis: axis, buckets: buckets, grain: grain, step_days: div(step, 86_400)}
  end

  defp trend_placements(filter, by, gate, mapping) do
    case by do
      :model ->
        trend_model_rows(filter) |> Enum.map(&{{&1.model || "Unknown", {:model, &1.model}}, &1})

      :work ->
        trend_work_rows(filter) |> Enum.map(&{{&1.activity, {:activity, &1.activity}}, &1})

      _ ->
        identity_rows(filter) |> Enum.map(&{place(&1, mapping, by, gate, filter), &1})
    end
  end

  defp trend_grain(filter, placed) do
    {from, to} = Filter.time_bounds(filter)

    earliest =
      placed
      |> Enum.map(fn {_target, row} -> row.at end)
      |> Enum.min(DateTime, fn -> DateTime.utc_now() end)

    duration = max(1, DateTime.diff(to || DateTime.utc_now(), from || earliest))
    grain = if duration > 172_800, do: :day, else: :hour
    step = if grain == :day, do: max(1, ceil(duration / (96 * 86_400))) * 86_400, else: 3_600

    {grain, step}
  end

  defp trend_model_rows(filter, repo_opts \\ []) do
    from(r in RequestRecord,
      as: :request,
      left_join: k in assoc(r, :virtual_key),
      as: :key,
      group_by: [
        coalesce(r.resolved_model, r.requested_model),
        fragment("date_trunc('hour', ?)", r.requested_at)
      ],
      select: %{
        model: coalesce(r.resolved_model, r.requested_model),
        at: type(fragment("date_trunc('hour', ?)", r.requested_at), :utc_datetime_usec),
        cost_usd: sum(r.cost_usd),
        requests: count(r.id),
        unpriced: filter(count(r.id), r.unpriced)
      }
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:overview))
    |> Repo.all(repo_opts)
  end

  defp trend_work_rows(filter) do
    purpose = Insights.purpose_expression(filter: filter)

    values = %{
      activity: purpose,
      at:
        dynamic(
          [request: r],
          type(fragment("date_trunc('hour', ?)", r.requested_at), :utc_datetime_usec)
        ),
      cost_usd: dynamic([request: r], r.cost_usd),
      unpriced: dynamic([request: r], r.unpriced)
    }

    query =
      from(r in RequestRecord, as: :request, left_join: k in assoc(r, :virtual_key), as: :key)
      |> Filter.Ecto.apply(filter, Bindings.get(:overview))
      |> select(^values)

    from(row in subquery(query),
      group_by: [row.activity, row.at],
      select: %{
        activity: row.activity,
        at: row.at,
        cost_usd: sum(row.cost_usd),
        requests: count(),
        unpriced: filter(count(), row.unpriced)
      }
    )
    |> Repo.all()
  end

  defp trend_axis(filter, placed, step) do
    {from, to} = Filter.time_bounds(filter)
    observed = Enum.map(placed, fn {_target, row} -> row.at end)
    from = from || Enum.min(observed, DateTime, fn -> DateTime.utc_now() end)
    to = to || DateTime.utc_now()

    first =
      DateTime.add(from, -rem(DateTime.to_unix(from), step), :second)
      |> DateTime.truncate(:second)

    Stream.iterate(first, &DateTime.add(&1, step, :second))
    |> Enum.take_while(&(DateTime.compare(&1, to) == :lt))
  end

  defp identity_rows(filter) do
    from(r in RequestRecord,
      as: :request,
      left_join: k in assoc(r, :virtual_key),
      as: :key,
      group_by: [
        r.project_id,
        r.virtual_key_id,
        r.account_uuid,
        r.asserted_user,
        r.application_name,
        fragment("date_trunc('hour', ?)", r.requested_at)
      ],
      select: %{
        project_id: type(r.project_id, Ecto.UUID),
        key_id: type(r.virtual_key_id, Ecto.UUID),
        account_uuid: r.account_uuid,
        asserted_user: r.asserted_user,
        application: r.application_name,
        at: type(fragment("date_trunc('hour', ?)", r.requested_at), :utc_datetime_usec),
        requests: count(r.id),
        unpriced: filter(count(r.id), r.unpriced),
        cost_usd: sum(r.cost_usd)
      }
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:overview))
    |> Repo.all()
  end

  defp place(row, mapping, by, gate, filter) do
    identity =
      Spend.identity_value(
        row.project_id,
        row.key_id || "",
        row.account_uuid,
        row.asserted_user,
        row.application
      )

    case Org.resolve(identity, mapping) do
      :unattributed -> {@unattributed, nil}
      {:principal, id} -> place_person(row, mapping, id, by, gate, filter)
    end
  end

  defp place_person(_row, mapping, id, :people, gate, _filter) do
    if Gate.persons_allowed?(gate),
      do: {mapping.principals[id].display_name, {:principal, id}},
      else: {"People withheld", nil}
  end

  defp place_person(row, mapping, id, :unit, _gate, filter) do
    case Org.unit_at(mapping, id, row.at) do
      nil ->
        {"Unplaced", nil}

      unit ->
        root =
          mapping.units
          |> Map.values()
          |> Enum.filter(fn candidate ->
            candidate.project_id == unit.project_id and
              (requested_units(filter) == [] or candidate.id in requested_units(filter)) and
              (candidate.id == unit.id or String.starts_with?(unit.path, candidate.path <> "/"))
          end)
          |> Enum.min_by(&String.length(&1.path), fn -> nil end)

        if root, do: {root.name, {:org_unit, root.id}}, else: {"Placed elsewhere", nil}
    end
  end

  defp part(label, rows, target) do
    %{
      label: label,
      target: target,
      value: sum_known(Enum.map(rows, & &1.cost_usd)),
      requests: Enum.sum_by(rows, & &1.requests),
      unpriced: Enum.sum_by(rows, & &1.unpriced)
    }
  end

  defp principal_id(_row, nil), do: nil

  defp principal_id(row, mapping) do
    identity =
      Spend.identity_value(
        row.project_id,
        row.key_id || "",
        row.account_uuid,
        row.asserted_user,
        row.application
      )

    case Org.resolve(identity, mapping) do
      {:principal, id} -> id
      :unattributed -> nil
    end
  end

  defp requested_units(filter) do
    Enum.flat_map(Filter.clauses(filter), fn
      {:org_unit, :eq, id} -> [id]
      {:org_unit, :in, ids} -> ids
      _ -> []
    end)
  end

  defp fold_units(parts, %{min_group_size: floor}, :unit) when floor > 1 do
    {hidden, visible} =
      Enum.split_with(parts, &(match?({:org_unit, _}, &1.target) and &1.members < floor))

    if hidden == [], do: visible, else: [combine("Units below group floor", hidden) | visible]
  end

  defp fold_units(parts, _gate, _by), do: parts

  # Unattributed spend is a remainder, not a leader: it ranks last.
  defp rank(parts) do
    {unattributed, rest} = Enum.split_with(parts, &(Map.get(&1, :kind) == :unattributed))
    Enum.sort_by(rest, &{not is_nil(&1.value), number(&1.value)}, :desc) ++ unattributed
  end

  defp number(nil), do: 0
  defp number(value), do: Decimal.to_float(value)

  defp top_people(parts, :people) do
    {named, remainders} = Enum.split_with(parts, &match?({:principal, _}, &1.target))
    {unattributed, others} = Enum.split_with(remainders, &(Map.get(&1, :kind) == :unattributed))
    {top, rest} = Enum.split(named, 10)
    remaining = rest ++ others

    if top == [] do
      parts
    else
      top ++ other_people(remaining) ++ unattributed
    end
  end

  defp top_people(parts, _by), do: parts

  defp other_people([]), do: []
  defp other_people(parts), do: [combine("Other people", parts) |> Map.put(:kind, :other)]

  defp combine(label, parts) do
    %{
      label: label,
      target: nil,
      value: sum_known(Enum.map(parts, & &1.value)),
      requests: Enum.sum_by(parts, & &1.requests),
      unpriced: Enum.sum_by(parts, & &1.unpriced)
    }
  end

  defp sum_known(values) do
    case Enum.reject(values, &is_nil/1) do
      [] -> nil
      known -> Enum.reduce(known, Decimal.new(0), &Decimal.add/2)
    end
  end
end
