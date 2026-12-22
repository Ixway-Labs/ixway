defmodule Ixway.Observe.Slice do
  @moduledoc """
  The query lane of the two fold-backed pages: a filtered Overview or Spend
  snapshot, read from Postgres (ADR-0064 P3-A).

  `Ixway.Observe.Overview` folds every window once per node and never sees
  a filter — a snapshot per (window × filter) would be per-viewer state
  wearing a hat. So when a clause set takes one of those pages off the
  fold, the page reads *this* instead: the same shape the fold publishes
  (`summary`, `hourly`, `models`, `keys`, `identities`), narrowed to the
  filter, stamped with when it was read, and refreshed on the page's own
  throttle rather than per event. The heading says "filtered · refreshed
  N s ago" because a filtered figure is a query, not a fold.

  ## Lanes — rollups when they can answer, raw rows otherwise

  Each figure is routed to the cheapest source that can still answer it
  exactly (`lanes/2`, pure):

    * **`:ledger`** — `ledger_rollups` (hour × model × backend): the
      summary, the histogram and the by-model table, when every clause is
      on `model` or `backend`, or when there are no clauses at all (a
      window the fold does not maintain, or an open-ended absolute range).
    * **`:spend`** — `spend_rollups`' `identity` partition (hour × the
      versioned composite `v2:project|key|account|user|application`): the
      summary, histogram, key and person tables, when every
      clause is on `key`, `user`, `principal` or `org_unit`. The composite carries the raw claims, so
      a person or unit clause resolves each bucket through
      `Ixway.Org.resolve/2` at read time — exactly as the Spend page's
      "By person" table resolves the fold — and a key clause matches the
      key component. In memory over a few hundred buckets, never a scan.
    * **`:raw`** — a `gateway_requests` aggregate through
      `Ixway.Query.Filter.Ecto.apply/4` on the `:overview` bindings, for
      any other clause set (`class`, a model *and* a key, a `contains`), a
      figure the chosen rollup cannot cross (keys under a model clause,
      models under a key clause), a bounded absolute range (the closing
      edge hour would need its own raw scan), or a tree the URL cannot
      spell.

  The rollup edge-hour trick applies unchanged: whole buckets from the
  first full hour, a raw scan of the partial opening hour, narrowed by the
  same clauses (`Ixway.Observe.Rollups`' `scope` option). Negation
  follows SQL: `not[model]=x` on the rollup excludes the `''`-for-nil
  bucket exactly as `NULL != 'x'` drops the raw row.

  ## Nil is not zero

  Every money and token figure is gated on its contributing row count the
  way `Ixway.Observe.Rollups` gates it: a slice nothing priced reports
  `nil`, never `$0`.

  ## Telemetry

  Every raw read carries `telemetry_options: [filtered_lane: true]`, so the
  fold-not-query guard in `IxwayWeb.SpendLiveTest` can keep counting
  *unmarked* ledger aggregates on the unfiltered path.
  """

  import Ecto.Query
  import Ixway.Observe.Coerce, only: [beginning_of_hour: 1]

  alias Ixway.Gateway.Key
  alias Ixway.Observe.{CostParts, InputTokens, RequestRecord, Rollups, Spend}
  alias Ixway.Org
  alias Ixway.Org.Mapping
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @figures [:summary, :hourly, :models, :keys, :identities]
  @rollup_ops [:eq, :in, :neq, :nin, :exists]
  @ledger_fields [:model, :backend]
  @identity_fields [:key, :user, :principal, :org_unit]
  @telemetry [telemetry_options: [filtered_lane: true]]

  @type figure :: :summary | :hourly | :models | :keys | :identities
  @type lane :: :ledger | :spend | :raw

  @type snapshot :: %{
          summary: map(),
          hourly: [%{at: DateTime.t(), count: non_neg_integer()}],
          models: [map()],
          keys: [map()],
          identities: [map()],
          lanes: %{figure() => lane()},
          read_at: DateTime.t(),
          from: DateTime.t(),
          live_rows: 0,
          drift: nil
        }

  @doc "The figures a snapshot carries, in the order the pages draw them."
  @spec figures() :: [figure()]
  def figures, do: @figures

  @doc """
  Which source answers each figure for this filter, at `now`. Pure.
  """
  @spec lanes(filter :: Filter.t(), now :: DateTime.t()) :: %{figure() => lane()}
  def lanes(%Filter{} = filter, now \\ DateTime.utc_now()) do
    fields = Filter.fields(filter)

    cond do
      not rollup_shaped?(filter, now) ->
        all(:raw)

      fields == [] ->
        %{summary: :ledger, hourly: :ledger, models: :ledger, keys: :spend, identities: :spend}

      subset?(fields, @ledger_fields) ->
        %{summary: :ledger, hourly: :ledger, models: :ledger, keys: :raw, identities: :raw}

      subset?(fields, @identity_fields) ->
        %{summary: :spend, hourly: :spend, models: :raw, keys: :spend, identities: :spend}

      true ->
        all(:raw)
    end
  end

  @doc "The source that answers one figure."
  @spec lane(figure :: figure(), filter :: Filter.t(), now :: DateTime.t()) :: lane()
  def lane(figure, %Filter{} = filter, now \\ DateTime.utc_now()) when figure in @figures,
    do: Map.fetch!(lanes(filter, now), figure)

  @doc """
  The summary over the window immediately before `filter`'s, of the same
  length, for a tile's "vs previous" — or `nil` for an unbounded window.

  A bounded absolute range is never rollup-shaped (its closing edge hour
  would need a raw scan), so reading `[from - length, from)` directly would
  aggregate the raw ledger over the whole previous window. When the open
  window is rollup-served, the previous one is instead the difference of
  two open-ended reads, `[from - length, now)` minus `[from, now)`: hour
  buckets plus each read's partial opening hour, as cheap as the page's own
  read. A filter the rollups cannot answer reads the bounded range on the raw
  lane, the lane its own figures already use.

  Only the additive counters a comparison needs are returned (`requests`,
  `unpriced`, `baseline_unpriced`, `cost_usd`, `saving_usd`), with this
  module's nil semantics: a money figure is nil when nothing in the previous
  window contributed to it. The shorter read runs first, so a request that
  settles between the two reads can only be counted in the longer one; it
  inflates the previous window by that request, never makes it negative.
  """
  @comparable [:requests, :unpriced, :baseline_unpriced, :cost_usd, :saving_usd]

  @spec previous_summary(
          filter :: Filter.t(),
          opts :: [now: DateTime.t(), mapping: Mapping.t(), telemetry_options: keyword()]
        ) ::
          map() | nil
  def previous_summary(%Filter{} = filter, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    case Filter.time_bounds(filter, now) do
      {nil, _to} ->
        nil

      {from, to} ->
        length = DateTime.diff(to || now, from, :second)
        previous_from = DateTime.add(from, -length, :second)
        opts = Keyword.put(opts, :figures, [:summary])
        open = %{filter | time_range: %{window: nil, from: previous_from, to: nil}}

        if is_nil(to) and lane(:summary, open, now) != :raw do
          current = read(%{open | time_range: %{open.time_range | from: from}}, opts).summary
          whole = read(open, opts).summary
          difference(whole, current)
        else
          bounded = %{filter | time_range: %{window: nil, from: previous_from, to: from}}
          bounded |> read(opts) |> Map.fetch!(:summary) |> Map.take(@comparable)
        end
    end
  end

  defp difference(whole, current) do
    Map.new(@comparable, fn field ->
      {field, minus(Map.get(whole, field), Map.get(current, field))}
    end)
  end

  defp minus(nil, _current), do: nil
  defp minus(whole, nil), do: whole
  defp minus(%Decimal{} = whole, %Decimal{} = current), do: Decimal.sub(whole, current)
  defp minus(whole, current) when is_integer(whole) and is_integer(current), do: whole - current

  @doc "Whether every figure was answered from an hour bucket — what the heading may claim."
  @spec rollup_served?(lanes :: %{figure() => lane()}) :: boolean()
  def rollup_served?(lanes), do: lanes |> Map.values() |> Enum.all?(&(&1 != :raw))

  # A rollup answers a flat conjunction of equality-shaped clauses with an
  # open end: a bounded range would need a second raw edge scan at `to`,
  # and an `or` or a text match has no bucket to sum.
  defp rollup_shaped?(filter, now) do
    {_from, to} = Filter.time_bounds(filter, now)
    leaves = Filter.leaves(filter)

    is_nil(to) and leaves == Filter.clauses(filter) and
      Enum.all?(leaves, fn {_field, op, _value} -> op in @rollup_ops end)
  end

  defp subset?(fields, allowed), do: Enum.all?(fields, &(&1 in allowed))

  defp all(lane), do: Map.new(@figures, &{&1, lane})

  @doc """
  The filtered snapshot. `opts[:now]` anchors a relative window;
  `opts[:mapping]` supplies the org mapping a person or unit clause
  resolves through (loaded once here otherwise); `opts[:figures]` names
  the figures the page draws (default: all five) — the rest come back
  empty and are absent from `lanes`, so a page that shows no key table
  neither pays for one nor reports its lane. `opts[:telemetry_options]`
  tags the ledger lane's edge-hour summary read for a caller that guards
  its page against unmarked ledger aggregates (raw reads always carry
  `filtered_lane: true`).
  """
  @spec read(
          filter :: Filter.t(),
          opts :: [
            now: DateTime.t(),
            mapping: Mapping.t(),
            figures: [figure()],
            telemetry_options: keyword()
          ]
        ) :: snapshot()
  def read(%Filter{} = filter, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    figures = Keyword.get(opts, :figures, @figures)
    lanes = filter |> lanes(now) |> Map.take(figures)
    {from, _to} = Filter.time_bounds(filter, now)
    from = from || earliest_request() || now

    ctx = %{
      filter: filter,
      from: from,
      now: now,
      bindings: Bindings.get(:overview),
      repo_opts: Keyword.take(opts, [:telemetry_options])
    }

    ctx =
      if :spend in Map.values(lanes) and Filter.fields(filter) != [] do
        mapping = Keyword.get_lazy(opts, :mapping, &Org.global_mapping/0)
        Map.put(ctx, :buckets, identity_buckets(ctx, mapping))
      else
        ctx
      end

    %{
      summary: figure(:summary, lanes[:summary], ctx),
      hourly: figure(:hourly, lanes[:hourly], ctx),
      models: figure(:models, lanes[:models], ctx),
      keys: figure(:keys, lanes[:keys], ctx),
      identities: figure(:identities, lanes[:identities], ctx),
      lanes: lanes,
      read_at: now,
      from: from,
      live_rows: 0,
      drift: nil
    }
  end

  # A figure the page did not ask for: empty, in the shape it would take.
  defp figure(:summary, nil, ctx), do: Map.put(empty_summary(), :from, ctx.from)
  defp figure(_figure, nil, _ctx), do: []

  ## The ledger lane — `ledger_rollups` plus the edge hour, both narrowed

  defp figure(:summary, :ledger, ctx), do: Rollups.summary(ctx.from, ledger_scope(ctx))
  defp figure(:hourly, :ledger, ctx), do: Rollups.hourly(ctx.from, ledger_scope(ctx))
  defp figure(:models, :ledger, ctx), do: Rollups.by_model(ctx.from, ledger_scope(ctx))

  ## The spend lane — the identity partition, resolved in memory

  defp figure(:keys, :spend, %{buckets: buckets}), do: key_slices(buckets)
  defp figure(:identities, :spend, %{buckets: buckets}), do: identity_slices(buckets)
  defp figure(:summary, :spend, %{buckets: buckets} = ctx), do: bucket_summary(buckets, ctx.from)
  defp figure(:hourly, :spend, %{buckets: buckets} = ctx), do: bucket_hourly(buckets, ctx)
  defp figure(:keys, :spend, ctx), do: Spend.by_dimension(:key, ctx.from)
  defp figure(:identities, :spend, ctx), do: Spend.by_dimension(:identity, ctx.from)

  ## The raw lane

  defp figure(:summary, :raw, ctx), do: raw_summary(ctx)
  defp figure(:hourly, :raw, ctx), do: raw_hourly(ctx)
  defp figure(:models, :raw, ctx), do: raw_models(ctx)
  defp figure(:keys, :raw, ctx), do: raw_keys(ctx)
  defp figure(:identities, :raw, ctx), do: raw_identities(ctx)

  defp ledger_scope(%{filter: filter, bindings: bindings} = ctx) do
    [
      buckets: bucket_clauses(Filter.clauses(filter)),
      edge: &Filter.Ecto.apply_clauses(&1, filter, bindings),
      repo_opts: Map.get(ctx, :repo_opts, [])
    ]
  end

  # The clause set spelled against the rollup row, where nil is stored as
  # `''`: a negative clause excludes that bucket the way SQL's NULL drops
  # the raw row, so the two halves of a window agree.
  defp bucket_clauses(clauses) do
    Enum.reduce(clauses, dynamic(true), fn clause, acc ->
      dynamic(^acc and ^bucket_clause(clause))
    end)
  end

  defp bucket_clause({field, op, value}) do
    column = rollup_column(field)

    case op do
      :eq ->
        dynamic([l], field(l, ^column) == ^value)

      :in ->
        dynamic([l], field(l, ^column) in ^value)

      :neq ->
        dynamic([l], field(l, ^column) != ^value and field(l, ^column) != "")

      :nin ->
        dynamic([l], field(l, ^column) not in ^value and field(l, ^column) != "")

      :exists ->
        if value,
          do: dynamic([l], field(l, ^column) != ""),
          else: dynamic([l], field(l, ^column) == "")
    end
  end

  defp rollup_column(:model), do: :resolved_model
  defp rollup_column(:backend), do: :backend_id

  ## Identity buckets

  # The identity partition's buckets for the window, kept when the composite
  # satisfies every clause. A key clause names the key by name — the way the
  # raw lane binds it — so the names resolve to ids once, here.
  defp identity_buckets(%{filter: filter, from: from, now: now}, mapping) do
    clauses = Filter.clauses(filter)
    key_ids = key_ids_by_name(clauses)
    known_keys = MapSet.new(Repo.all(from k in Key, select: type(k.id, Ecto.UUID)))
    env = %{mapping: mapping, key_ids: key_ids, known_keys: known_keys, now: now}

    :identity
    |> Spend.buckets(from)
    |> Enum.filter(fn bucket ->
      identity = Org.parse_identity(bucket.value)
      Enum.all?(clauses, &identity_matches?(&1, identity, bucket.value, env))
    end)
  end

  defp key_ids_by_name(clauses) do
    names =
      Enum.flat_map(clauses, fn
        {:key, op, value} when op in [:eq, :neq] -> [value]
        {:key, op, values} when op in [:in, :nin] -> values
        _other -> []
      end)

    case names do
      [] -> %{}
      names -> Map.new(Repo.all(from k in Key, where: k.name in ^names, select: {k.name, k.id}))
    end
  end

  # A key with no row behind it is a deleted key: it has no name for a key
  # clause to match, exactly as the raw lane's LEFT JOIN yields NULL.
  defp identity_matches?({:key, :exists, value}, identity, _composite, env),
    do: MapSet.member?(env.known_keys, identity.key_id || "") == value

  defp identity_matches?({:key, op, value}, identity, _composite, env) do
    subject = if MapSet.member?(env.known_keys, identity.key_id || ""), do: identity.key_id
    wanted = value |> List.wrap() |> Enum.map(&Map.get(env.key_ids, &1)) |> Enum.reject(&is_nil/1)
    column_match?(op, subject, wanted)
  end

  defp identity_matches?({:user, :exists, value}, identity, _composite, _env),
    do: identity.account_uuid != nil == value

  defp identity_matches?({:user, op, value}, identity, _composite, _env),
    do: column_match?(op, identity.account_uuid, List.wrap(value))

  defp identity_matches?({:principal, op, value}, _identity, composite, env) do
    subject =
      case Org.resolve(composite, env.mapping) do
        {:principal, id} -> id
        :unattributed -> Org.unattributed_value()
      end

    case op do
      :exists -> subject != Org.unattributed_value() == value
      _selects -> select_match?(op, subject, List.wrap(value))
    end
  end

  defp identity_matches?({:org_unit, op, value}, _identity, composite, env) do
    unit =
      case Org.resolve(composite, env.mapping) do
        {:principal, id} -> Org.unit_at(env.mapping, id, env.now)
        :unattributed -> nil
      end

    case op do
      :exists -> unit != nil == value
      _selects -> select_match?(op, unit && unit.id, subtree(List.wrap(value), env.mapping))
    end
  end

  # SQL's answer for a plain column: a NULL subject satisfies no comparison,
  # positive or negative; only `exists`, handled above, speaks to it.
  defp column_match?(_op, nil, _wanted), do: false
  defp column_match?(op, subject, wanted) when op in [:eq, :in], do: subject in wanted
  defp column_match?(op, subject, wanted) when op in [:neq, :nin], do: subject not in wanted

  # `Ixway.Org.identity_clause/4`'s answer: the negative is the negation of
  # the positive, and `unattributed` is a value a clause can name.
  defp select_match?(op, subject, wanted) when op in [:eq, :in], do: subject in wanted
  defp select_match?(op, subject, wanted) when op in [:neq, :nin], do: subject not in wanted

  # A unit and every unit beneath it, by the materialized path — the
  # recursion `org_unit` means by default (ADR-0065).
  defp subtree(unit_ids, %Mapping{units: units}),
    do: Enum.flat_map(unit_ids, &beneath(Map.get(units, &1), units))

  defp beneath(nil, _units), do: []

  defp beneath(unit, units) do
    prefix = unit.path <> "/"

    for {id, candidate} <- units,
        candidate.project_id == unit.project_id,
        id == unit.id or String.starts_with?(candidate.path, prefix),
        do: id
  end

  # `Ixway.Observe.Spend.by_dimension/2`'s shape, folded from the buckets a
  # filter kept: one slice per key id, labelled by name, the keyless and the
  # deleted-key remainders named for what they are.
  defp key_slices(buckets) do
    grouped = Enum.group_by(buckets, &Org.parse_identity(&1.value).key_id)
    ids = grouped |> Map.keys() |> Enum.reject(&is_nil/1)
    names = Map.new(Repo.all(from k in Key, where: k.id in ^ids, select: {k.id, k.name}))

    grouped
    |> Enum.map(fn {key_id, group} ->
      label =
        cond do
          is_nil(key_id) -> "unattributed"
          name = Map.get(names, key_id) -> name
          true -> "deleted key " <> String.slice(key_id, 0, 8)
        end

      slice(:key, key_id, label, group)
    end)
    |> Spend.sort_slices()
  end

  defp identity_slices(buckets) do
    buckets
    |> Enum.group_by(& &1.value)
    |> Enum.map(fn {value, group} -> slice(:identity, value, value || "unattributed", group) end)
    |> Spend.sort_slices()
  end

  defp slice(dimension, value, label, group) do
    Map.merge(%{dimension: dimension, value: value, label: label}, fold_counters(group))
  end

  defp bucket_summary(buckets, from), do: buckets |> fold_counters() |> Map.put(:from, from)

  defp bucket_hourly(buckets, %{from: from, now: now}) do
    counted =
      buckets
      |> Enum.group_by(&DateTime.truncate(&1.bucket_start, :second))
      |> Map.new(fn {at, group} -> {at, group |> Enum.map(&int(&1.requests)) |> Enum.sum()} end)

    zero_fill(counted, from, now)
  end

  # The nil semantics `Ixway.Observe.Spend.by_dimension/2` applies when it
  # merges buckets: a figure is nil exactly when no row contributed to it.
  defp fold_counters(group) do
    requests = sum_int(group, :requests)
    unpriced = sum_int(group, :unpriced)
    saving_rows = sum_int(group, :saving_rows)
    baseline_rows = sum_int(group, :baseline_rows)
    token_rows = sum_int(group, :token_rows)

    %{
      requests: requests,
      errors: sum_int(group, :errors),
      refused: sum_int(group, :refused),
      unpriced: unpriced,
      baseline_unpriced: sum_int(group, :baseline_unpriced),
      interrupted: sum_int(group, :interrupted),
      cost_usd: gated_decimal(requests - unpriced, group, :cost_usd),
      saving_usd: gated_decimal(saving_rows, group, :saving_usd),
      baseline_cost_usd: gated_decimal(baseline_rows, group, :baseline_cost_usd),
      input_tokens: gated_tokens(token_rows, group, :input_tokens),
      output_tokens: gated_tokens(token_rows, group, :output_tokens),
      cache_read_tokens: gated_tokens(token_rows, group, :cache_read_tokens)
    }
    |> Map.merge(CostParts.sum(group))
    |> Map.merge(InputTokens.sum(group))
  end

  ## Raw reads

  defp base(%{filter: filter, bindings: bindings, now: now}) do
    from(r in RequestRecord,
      as: :request,
      left_join: k in assoc(r, :virtual_key),
      as: :key
    )
    |> Filter.Ecto.apply(filter, bindings, now)
  end

  defp raw_summary(ctx) do
    row =
      Repo.one(
        ctx
        |> base()
        |> select([request: r], %{
          requests: count(r.id),
          errors: filter(count(r.id), r.status != "ok"),
          unpriced: filter(count(r.id), r.unpriced),
          baseline_unpriced: filter(count(r.id), r.baseline_unpriced),
          interrupted: filter(count(r.id), r.interrupted),
          saving_rows: filter(count(r.id), not is_nil(r.saving_usd)),
          baseline_rows: filter(count(r.id), not is_nil(r.baseline_cost_usd)),
          token_rows: filter(count(r.id), fragment("? \\? 'input_tokens'", r.usage)),
          cost_usd: sum(r.cost_usd),
          saving_usd: sum(r.saving_usd),
          baseline_cost_usd: sum(r.baseline_cost_usd),
          input_tokens: sum(fragment("(?->>'input_tokens')::bigint", r.usage)),
          output_tokens: sum(fragment("(?->>'output_tokens')::bigint", r.usage)),
          cache_read_tokens: sum(fragment("(?->>'cache_read_tokens')::bigint", r.usage))
        })
        |> select_merge(^%{refused: Rollups.refused_count()})
        |> select_merge(^CostParts.edge_select())
        |> select_merge(^InputTokens.edge_select()),
        @telemetry
      )

    [row] |> fold_counters() |> Map.put(:from, ctx.from)
  end

  defp raw_hourly(%{from: from, now: now} = ctx) do
    counted =
      Repo.all(
        ctx
        |> base()
        |> group_by([request: r], fragment("date_trunc('hour', ?)", r.requested_at))
        |> select([request: r], {fragment("date_trunc('hour', ?)", r.requested_at), count(r.id)}),
        @telemetry
      )
      |> Map.new(fn {at, count} -> {at |> to_utc() |> DateTime.truncate(:second), count} end)

    zero_fill(counted, from, now)
  end

  defp raw_models(ctx) do
    Repo.all(
      ctx
      |> base()
      |> group_by([request: r], [r.resolved_model, r.backend_id])
      |> select([request: r], %{
        model: r.resolved_model,
        backend_id: r.backend_id,
        requests: count(r.id),
        unpriced: filter(count(r.id), r.unpriced),
        token_rows: filter(count(r.id), fragment("? \\? 'input_tokens'", r.usage)),
        cost_usd: sum(r.cost_usd),
        input_tokens: sum(fragment("(?->>'input_tokens')::bigint", r.usage)),
        output_tokens: sum(fragment("(?->>'output_tokens')::bigint", r.usage))
      })
      |> select_merge(^CostParts.edge_select())
      |> select_merge(^InputTokens.edge_select()),
      @telemetry
    )
    |> Enum.map(fn group ->
      %{
        model: group.model,
        backend_id: group.backend_id,
        requests: group.requests,
        unpriced: group.unpriced,
        cost_usd: gated_decimal(group.requests - group.unpriced, [group], :cost_usd),
        input_tokens: gated_tokens(group.token_rows, [group], :input_tokens),
        output_tokens: gated_tokens(group.token_rows, [group], :output_tokens)
      }
      |> Map.merge(CostParts.sum([group]))
      |> Map.merge(InputTokens.sum([group]))
    end)
    |> Enum.sort_by(&{cost_sort(&1.cost_usd), &1.requests}, :desc)
  end

  defp raw_keys(ctx) do
    Repo.all(
      ctx
      |> base()
      |> group_by([request: r, key: k], [r.virtual_key_id, k.name])
      |> select([request: r, key: k], %{
        value: type(r.virtual_key_id, Ecto.UUID),
        name: k.name
      })
      |> select_counters(),
      @telemetry
    )
    |> Enum.map(fn row ->
      label =
        cond do
          is_nil(row.value) -> "unattributed"
          row.name -> row.name
          true -> "deleted key " <> String.slice(row.value, 0, 8)
        end

      slice(:key, row.value, label, [row])
    end)
    |> Spend.sort_slices()
  end

  # Grouped by the same expression the rollup stores (`Ixway.Observe.Spend`'s
  # frozen-project composite), so a folded slice and a queried one name an
  # identity byte-for-byte alike.
  defp raw_identities(ctx) do
    Repo.all(
      ctx
      |> base()
      |> group_by(
        [request: r],
        fragment(
          "ixway_reporting_identity(?, ?, ?, ?, ?)",
          r.project_id,
          r.virtual_key_id,
          r.account_uuid,
          r.asserted_user,
          r.application_name
        )
      )
      |> select([request: r], %{
        value:
          fragment(
            "ixway_reporting_identity(?, ?, ?, ?, ?)",
            r.project_id,
            r.virtual_key_id,
            r.account_uuid,
            r.asserted_user,
            r.application_name
          )
      })
      |> select_counters(),
      @telemetry
    )
    |> Enum.map(fn row ->
      value = if row.value == Spend.blank_identity(), do: nil, else: row.value
      slice(:identity, value, value || "unattributed", [row])
    end)
    |> Spend.sort_slices()
  end

  # The counters `Ixway.Observe.Spend`'s edge query selects, so a raw slice
  # and a bucket-folded one carry the same fields.
  defp select_counters(query) do
    select_merge(query, [request: r], %{
      requests: count(r.id),
      errors: filter(count(r.id), r.status != "ok"),
      unpriced: filter(count(r.id), r.unpriced),
      baseline_unpriced: filter(count(r.id), r.baseline_unpriced),
      interrupted: filter(count(r.id), r.interrupted),
      saving_rows: filter(count(r.id), not is_nil(r.saving_usd)),
      baseline_rows: filter(count(r.id), not is_nil(r.baseline_cost_usd)),
      token_rows: filter(count(r.id), fragment("? \\? 'input_tokens'", r.usage)),
      cost_usd: sum(r.cost_usd),
      saving_usd: sum(r.saving_usd),
      baseline_cost_usd: sum(r.baseline_cost_usd),
      input_tokens: sum(fragment("(?->>'input_tokens')::bigint", r.usage)),
      output_tokens: sum(fragment("(?->>'output_tokens')::bigint", r.usage)),
      cache_read_tokens: sum(fragment("(?->>'cache_read_tokens')::bigint", r.usage))
    })
    |> select_merge(^%{refused: Rollups.refused_count()})
    |> select_merge(^CostParts.edge_select())
    |> select_merge(^InputTokens.edge_select())
  end

  ## Plumbing

  defp empty_summary do
    %{
      requests: 0,
      errors: 0,
      refused: 0,
      unpriced: 0,
      baseline_unpriced: 0,
      interrupted: 0,
      cost_usd: nil,
      saving_usd: nil,
      baseline_cost_usd: nil,
      input_tokens: nil,
      output_tokens: nil,
      cache_read_tokens: nil
    }
    |> Map.merge(InputTokens.unknown(0))
  end

  defp earliest_request, do: Repo.one(from r in RequestRecord, select: min(r.requested_at))

  # Zero-filled and ascending from the window's opening hour to now, as
  # `Ixway.Observe.Rollups.hourly/2` fills it.
  defp zero_fill(counted, from, now) do
    start = from |> DateTime.truncate(:second) |> beginning_of_hour()
    hours = max(DateTime.diff(now, start, :second) |> div(3600), 0)

    for offset <- 0..hours do
      at = DateTime.add(start, offset * 3600, :second)
      %{at: at, count: Map.get(counted, at, 0)}
    end
  end

  defp to_utc(%DateTime{} = at), do: at
  defp to_utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  defp sum_int(group, field), do: group |> Enum.map(&int(Map.get(&1, field))) |> Enum.sum()

  defp int(nil), do: 0
  defp int(value) when is_integer(value), do: value
  defp int(%Decimal{} = value), do: Decimal.to_integer(value)

  defp gated_decimal(contributing, _group, _field) when contributing <= 0, do: nil

  defp gated_decimal(_contributing, group, field) do
    case group |> Enum.map(&Map.get(&1, field)) |> Enum.reject(&is_nil/1) do
      [] -> nil
      values -> Enum.reduce(values, Decimal.new(0), &Decimal.add/2)
    end
  end

  # Token sums stay Decimal, as the rollups report them and as every
  # consumer was built to read them.
  defp gated_tokens(contributing, _group, _field) when contributing <= 0, do: nil

  defp gated_tokens(_contributing, group, field),
    do: group |> Enum.map(&int(Map.get(&1, field))) |> Enum.sum() |> Decimal.new()

  # Sort key only, never accounting.
  defp cost_sort(nil), do: -1.0
  defp cost_sort(%Decimal{} = value), do: Decimal.to_float(value)
end
