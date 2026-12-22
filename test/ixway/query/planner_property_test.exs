defmodule Ixway.Query.PlannerPropertyTest do
  @moduledoc """
  The single most valuable test of the query surface (ADR-0068, D5): for
  every spec the generator can build, the SQL the planner emits names only
  `ixq_*` relations, carries no write or session keyword, binds every
  literal as a parameter, and — under a project-scoped caller — carries
  the scope predicate or explicitly refuses spend rollups without proven
  project ownership.

  The generator covers every published entity, every queryable field as a
  group key or a filter leaf with every operator its type accepts, every
  measure with every aggregation it declares, every time grain, every
  shape, nested `and`/`or`/`not` trees, the `last` presets and absolute
  ranges, `order_by` over the result columns, and limits.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ixway.Query.{Filter, Honesty, Model, Planner, Problem, Scope, Spec, Text}

  @forbidden ~r/\b(INSERT|UPDATE|DELETE|DROP|ALTER|CREATE|TRUNCATE|COPY|GRANT|REVOKE|SET|BEGIN|COMMIT|ROLLBACK)\b/i
  @now ~U[2026-08-28 12:00:00Z]
  @injections [
    "'; DROP TABLE gateway_requests; --",
    "model) OR 1=1 --",
    "$1; SELECT",
    "\" OR \"\"=\"",
    "%_\\"
  ]

  property "every generated spec plans to SQL over ixq_ views with every literal bound" do
    check all(spec <- spec(), max_runs: 300) do
      assert {:ok, plan} = Planner.plan(spec, Scope.universal(), now: @now)
      {sql, params} = Planner.to_sql(plan)

      relations = Regex.scan(~r/(?:FROM|JOIN)\s+"?(\w+)"?/i, sql) |> Enum.map(&Enum.at(&1, 1))
      assert relations != []
      assert Enum.all?(relations, &String.starts_with?(&1, "ixq_")), sql

      # One join per traversed path, named for it, and none the spec did not
      # ask for. A histogram plans its filtered base twice — once for the
      # values, once for their bounds — so every relation appears twice.
      base = ["ixq_#{spec.from}" | for(j <- joins_of(spec), do: "ixq_#{j.to}")]
      expected = if plan.histogram, do: base ++ base, else: base
      assert Enum.sort(relations) == Enum.sort(expected), sql

      refute sql =~ @forbidden, sql
      refute sql =~ ";", sql

      for literal <- literals(spec) do
        if literal in @injections,
          do: refute(sql =~ literal, "#{inspect(literal)} inline in #{sql}")

        assert bound?(params, literal), "#{inspect(literal)} not bound in #{inspect(params)}"
      end

      assert (plan.limit + 1) in params

      # Every ORDER BY sorts nulls last: an unpriced sum must never outrank a
      # priced one, whichever direction the reader asked for.
      if spec.order_by != [] or spec.aggregate != [] do
        assert sql =~ "NULLS LAST", sql
        refute sql =~ ~r/(ASC|DESC)(?! NULLS LAST)/, sql
      end
    end
  end

  property "a project-scoped caller gets a scope predicate or an explicit unprovable-spend refusal" do
    check all(
            spec <- spec(),
            projects <- list_of(uuid(), min_length: 1, max_length: 3),
            max_runs: 200
          ) do
      case Planner.plan(spec, %{Scope.universal() | projects: projects}, now: @now) do
        {:ok, plan} ->
          assert_scoped_plan(spec, plan, projects)

        {:error, [%Problem{path: "from", message: message}]} ->
          # Generated spend remains covered: its combined historical rows
          # must refuse explicitly rather than look like an empty population.
          assert spec.from == :spend
          assert message =~ "Project-scoped spend rollups require the key partition."
          assert message =~ "Use requests for spend by model, backend or person"
          assert message =~ "historical combined rollups cannot prove project ownership."
      end
    end
  end

  defp assert_scoped_plan(spec, plan, projects) do
    view = Model.view(spec.from)
    {sql, params} = Planner.to_sql(plan)

    # `prices` is the one entity without a project column — a lookup
    # every project shares — and the only one planned without the predicate.
    # Every scan of the root view — a histogram plans it twice, in
    # subqueries with their own aliases — opens its WHERE with the
    # predicate on its own alias, before anything the spec asked for.
    if view.project_column do
      aliases =
        Regex.scan(~r/FROM "ixq_#{spec.from}" AS (\w+)/, sql) |> Enum.map(&Enum.at(&1, 1))

      assert aliases != []

      for alias <- aliases do
        assert sql =~ ~r/WHERE \(#{alias}\."#{view.project_column}" = ANY\(\$\d+\)\)/, sql
      end

      assert Enum.map(projects, &Ecto.UUID.dump!/1) in params
    else
      assert spec.from == :prices
    end

    # A joined view carries the predicate on its own side too.
    for join <- joins_of(spec), column = Model.view(join.to).project_column do
      assert sql =~ ~r/LEFT OUTER JOIN "ixq_#{join.to}" AS \w+ ON .*\w+\."#{column}" = ANY/, sql
    end
  end

  # The wire parser removes singleton groups and combines adjacent groups
  # with the same operator. Everything else must survive the first trip.
  property "the wire form round-trips" do
    check all(spec <- spec(), max_runs: 200) do
      assert {:ok, first} =
               spec |> Spec.to_map() |> Jason.encode!() |> Jason.decode!() |> Spec.parse()

      # Derive the expected tree from the input so changing OR to AND, losing
      # a negation, or dropping any other spec field fails on the first trip.
      expected = put_in(spec.filter.where, canonical_where(spec.filter.where))
      assert first == expected

      assert {:ok, ^first} =
               first |> Spec.to_map() |> Jason.encode!() |> Jason.decode!() |> Spec.parse()
    end
  end

  # The typed form is the wire form's sibling (ADR-0068): every spec has a
  # canonical text, and it reads back as the same spec — which is what lets
  # the explorer's builder and text box both re-render from one AST.
  property "the text form round-trips" do
    check all(spec <- spec(), max_runs: 300) do
      assert {:ok, normal} = spec |> Spec.to_map() |> Spec.parse()
      text = Text.to_text(normal)
      assert {:ok, ^normal} = Text.parse(text), text
    end
  end

  defp canonical_where({:not, child}), do: {:not, canonical_where(child)}

  defp canonical_where({kind, [child]}) when kind in [:and, :or], do: canonical_where(child)

  defp canonical_where({kind, children}) when kind in [:and, :or] do
    terms =
      Enum.flat_map(children, fn child ->
        case canonical_where(child) do
          {^kind, nested} -> nested
          other -> [other]
        end
      end)

    {kind, terms}
  end

  defp canonical_where(leaf_or_nil), do: leaf_or_nil

  ## Generators

  # Only specs the honesty rules (Ixway.Query.Honesty) admit: a lone partition
  # sum or a pie of a percentile is refused by design, and has its own tests.
  defp spec do
    StreamData.filter(unfiltered_spec(), &(Honesty.check(&1) == :ok), 500)
  end

  defp unfiltered_spec do
    gen all(
          entity <- member_of(Model.published()),
          grouped? <- boolean(),
          filter <- filter(entity),
          group_by <- group_by(entity, grouped?, span_seconds(filter)),
          aggregate <- aggregate(entity, grouped?),
          order_by <- order_by(entity, group_by, aggregate),
          limit <- one_of([constant(nil), integer(1..20_000)]),
          shape <- member_of(Spec.shapes())
        ) do
      %Spec{
        from: entity,
        filter: filter,
        group_by: group_by,
        aggregate: aggregate,
        order_by: order_by,
        limit: limit,
        shape: shape
      }
    end
  end

  # Every field a query may name: the entity's own with a view column and
  # every field of every traversable join, so each join path is generated.
  defp queryable(entity), do: Model.queryable_fields(entity)

  defp own(entity) do
    view = Model.view(entity)
    entity |> Model.fields() |> Enum.filter(&Map.has_key?(view.columns, &1.name))
  end

  defp joins_of(%Spec{from: entity} = spec) do
    (for(f when is_atom(f) <- spec.group_by, do: f) ++ Filter.fields(spec.filter))
    |> Enum.map(&Model.join_of(entity, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp group_by(_entity, false, _span), do: constant([])

  # Only grains the planner's 10,000-bucket guard admits over this window;
  # the guard itself is a unit test.
  defp group_by(entity, true, span) do
    fields = entity |> queryable() |> Enum.filter(&Model.groupable?/1) |> Enum.map(& &1.name)

    grains =
      Enum.filter([minute: 60, hour: 3_600, day: 86_400, week: 604_800, month: 2_592_000], fn {_g,
                                                                                               secs} ->
        is_nil(span) or div(span, secs) <= 10_000
      end)
      |> Keyword.keys()
      |> Kernel.++([:auto])

    # `list_of |> uniq`, not `uniq_list_of`: an entity with few fields makes
    # StreamData give up on consecutive duplicates before it fills the list.
    gen all(
          time <- one_of([constant([]), map(member_of(grains), &[{:time, &1}])]),
          dims <- map(list_of(member_of(fields), max_length: 2), &Enum.uniq/1)
        ) do
      # spend is partitioned: one partition dimension per query.
      dims = if entity == :spend, do: Enum.take(dims, 1), else: dims
      time ++ dims
    end
  end

  defp aggregate(_entity, false), do: constant([])

  defp aggregate(entity, true) do
    choices =
      [{:count, nil}] ++
        for m <- Model.measures(entity),
            agg <- m.aggs,
            do: {agg, if(agg == :error_rate, do: :error_rate, else: m.name)}

    gen all(picks <- map(list_of(member_of(choices), min_length: 1, max_length: 3), &Enum.uniq/1)) do
      Enum.map(picks, fn {agg, measure} ->
        %{agg: agg, measure: measure, as: Spec.default_alias(agg, measure)}
      end)
    end
  end

  defp filter(entity) do
    view = Model.view(entity)

    gen all(
          range <- time_range(view.ledger_grain),
          where <- one_of([constant(nil), where_tree(entity, 2)])
        ) do
      %Filter{entity: entity, time_range: range, where: where}
    end
  end

  defp time_range(ledger_grain) do
    presets = ~w(hour day week month quarter)a ++ Filter.calendar_windows()
    relative = map(member_of(presets), &%{window: &1, from: nil, to: nil})

    absolute =
      gen all(days <- integer(1..89), hours <- integer(0..23)) do
        from = DateTime.add(@now, -days, :day)
        %{window: nil, from: from, to: DateTime.add(from, hours + 1, :hour)}
      end

    if ledger_grain,
      do: one_of([relative, absolute]),
      else: one_of([constant(nil), relative, absolute])
  end

  defp where_tree(entity, 0), do: leaf(entity)

  defp where_tree(entity, depth) do
    one_of([
      leaf(entity),
      map(list_of(where_tree(entity, depth - 1), min_length: 1, max_length: 3), &{:and, &1}),
      map(list_of(where_tree(entity, depth - 1), min_length: 1, max_length: 3), &{:or, &1}),
      # `Filter.parse/2` folds `not` over a leaf into the leaf's negation,
      # which for a boolean or timestamp field is an operator the field
      # does not accept; so `not` wraps a branch of two or more here.
      map(
        list_of(where_tree(entity, depth - 1), min_length: 2, max_length: 3),
        &{:not, {:and, &1}}
      )
    ])
  end

  defp leaf(entity) do
    # `dimension` on spend is the planner's to pin; a second partition
    # field beside a group key would be a legitimate refusal, not SQL.
    fields = if entity == :spend, do: [], else: queryable(entity)

    if fields == [] do
      constant({:dimension, :eq, "model"})
    else
      gen all(
            field <- member_of(fields),
            op <- member_of(field.ops),
            value <- value(field.type, op)
          ) do
        {field.name, op, value}
      end
    end
  end

  defp value(_type, :exists), do: boolean()

  defp value(type, op) when op in [:in, :nin],
    do: list_of(scalar(type), min_length: 1, max_length: 3)

  defp value(type, :between), do: map({scalar(type), scalar(type)}, fn {a, b} -> {a, b} end)
  defp value(_type, op) when op in [:contains, :starts_with], do: text()
  defp value(type, _op), do: scalar(type)

  defp scalar(:string), do: text()
  defp scalar(:enum), do: text()
  defp scalar(:prose), do: text()
  defp scalar(:uuid), do: uuid()
  defp scalar(:integer), do: integer(0..100_000)
  defp scalar(:decimal), do: map(integer(0..100_000), &Decimal.new(1, &1, -2))
  defp scalar(:boolean), do: boolean()
  defp scalar(:timestamp), do: map(integer(-1_000_000..0), &DateTime.add(@now, &1, :second))

  # Injection-shaped text among the ordinary kind.
  defp text do
    one_of([
      string(:alphanumeric, min_length: 1, max_length: 12),
      member_of(@injections)
    ])
  end

  defp span_seconds(%Filter{} = filter) do
    case Filter.time_bounds(filter, @now) do
      {nil, _} -> nil
      {from, to} -> DateTime.diff(to || @now, from, :second)
    end
  end

  defp uuid, do: map(binary(length: 16), &Ecto.UUID.load!/1)

  defp order_by(entity, [], []) do
    names = entity |> own() |> Enum.map(&Atom.to_string(&1.name))
    one_of([constant([]), map({member_of(names), member_of([:asc, :desc])}, &[&1])])
  end

  defp order_by(_entity, group_by, aggregate) do
    names =
      Enum.map(group_by, fn
        {:time, _} -> "time"
        f -> Atom.to_string(f)
      end) ++ Enum.map(aggregate, & &1.as)

    one_of([constant([]), map({member_of(names), member_of([:asc, :desc])}, &[&1])])
  end

  ## Literals

  # Every value the spec put in a filter leaf, flattened the way Ecto binds
  # it: `in` lists stay lists, a `between` pair is two params, `contains`
  # arrives wrapped in `%`.
  defp literals(%Spec{filter: filter}) do
    filter
    |> Filter.leaves()
    |> Enum.flat_map(fn
      {_f, :exists, _v} -> []
      {_f, op, v} when op in [:contains, :starts_with] -> [v]
      {_f, :between, {a, b}} -> [a, b]
      {_f, op, v} when op in [:in, :nin] -> v
      {_f, _op, v} -> [v]
    end)
    |> Enum.reject(&(is_boolean(&1) or is_nil(&1)))
  end

  # A literal is bound when it is a parameter, an element of a list
  # parameter, a uuid the schema dumped to its 16 bytes, or — for
  # `contains`/`starts_with` — inside a pattern parameter with its
  # wildcards escaped.
  defp bound?(params, literal) do
    dumped = if is_binary(literal), do: Ecto.UUID.dump(literal), else: :error

    Enum.any?(params, fn
      ^literal ->
        true

      # The schema casts to microsecond precision; the instant is the same.
      %DateTime{} = t when is_struct(literal, DateTime) ->
        DateTime.compare(t, literal) == :eq

      list when is_list(list) ->
        literal in list or (dumped != :error and elem(dumped, 1) in list)

      bytes when dumped != :error and bytes == elem(dumped, 1) ->
        true

      pattern when is_binary(pattern) and is_binary(literal) ->
        String.contains?(pattern, escape(literal))

      _other ->
        false
    end)
  end

  defp escape(text), do: String.replace(text, ~r/[\\%_]/, "\\\\\\0")
end
