defmodule Ixway.Observe.Rollups do
  @moduledoc """
  Incremental aggregates over the settled-request ledger, and the reads that
  use them.

  The overview's reconcile and the budget re-warm used to recompute full
  windows from raw ledger rows — a 30-day aggregate over every request ever
  settled, per node, every 15 seconds. Instead, the writer folds each commit
  batch into `ledger_rollups` (hour × model × backend, additive upsert) and
  `budget_spend_rollups` ({key, window}), and the window reads here sum a
  few hundred bucket rows plus a raw scan of only the **partial edge hour**,
  so they stay exact for arbitrary window starts while their cost stops
  growing with ledger size. Retention can prune raw rows without dashboards
  losing history — the buckets survive.

  ## Nil is not zero

  The raw queries sum nullable columns, where "no row could be priced" reads
  as `nil`, never `0`. Buckets keep that distinction through
  counters: priced rows are `requests - unpriced`, and `saving_rows` /
  `token_rows` count the rows that contributed a non-NULL saving or usage.
  A merged window reports `nil` exactly when no contributing row existed.

  ## Token figures: Input beside the provider's raw meter

  `total_input_tokens` is **Input** (`Ixway.Pricing.total_input/1`):
  uncached input plus cache reads plus cache writes, folded per request with
  the provider-style discriminator, so it means the same for every provider.
  `uncached_input_tokens` and `cache_write_tokens` are its parts, beside
  `cache_read_tokens`. `Ixway.Observe.InputTokens` owns all three — the
  writer's fold, the rebuild SQL and the edge-hour select — and their
  known/unknown rule: buckets folded before the columns existed are `NULL`,
  and a window that includes any usage-reporting request in such a bucket
  reads all three as `nil` (with `input_unknown_rows` saying how many
  requests) until the rollups are rebuilt. A partial sum is never returned
  as the total.

  `input_tokens` is kept as the provider's own `usage.input_tokens` summed
  as reported, for compatibility. That meter is not one quantity:
  Anthropic's excludes everything read from or written to the prompt cache,
  OpenAI-style usage (`input_includes_cached`) includes it. So it is neither
  Input nor Uncached input, and a page must not label it either.

  ## Refused is part of errors, not beside it

  `errors` counts every row that did not settle `ok`, and that meaning is
  kept because other readers depend on it. `refused` counts the subset the
  gateway refused by its own policy — a key's rate limit or budget,
  `Ixway.Gateway.Refusal.refused?/2` — so a page can say "3 not ok · 12
  refused by policy" instead of calling a burst of rate-limit refusals a
  failing gateway. Everything else that was not ok (faults and client
  cancellations) is `errors - refused`.

  Buckets written before the counter existed read `refused = 0` until the
  rollups are rebuilt (Settings → Instance → Operations → Rebuild rollups, or
  `mix ixway.rollups.rebuild`); until then their refusals are counted with
  the rest of the not-ok rows. `conservation_findings/1` reports that gap,
  so the audit says when a rebuild is due.

  ## Speed counters

  Each ledger bucket also sums its provider-speed samples
  (`Ixway.Latency.Sample`): streaming first-byte time, output tokens and
  generation seconds, and non-streaming duration, each with its row count.
  `Ixway.Latency.Baseline` reads them as a recency-weighted long-run speed
  per backend and model. Buckets written before the counters existed read
  zero samples, meaning no evidence, until the rollups are rebuilt.

  ## Failure posture

  The writer applies rollups as an isolated batch side effect: a failed
  upsert loses that batch's increments, loudly, and never the ledger rows.
  `mix ixway.rollups.rebuild` re-derives both tables from raw rows for
  drift repair.
  """

  import Ecto.Query
  import Ixway.Observe.Coerce, only: [beginning_of_hour: 1]

  alias Ixway.Gateway.{Budget, Refusal}
  alias Ixway.Latency.Sample
  alias Ixway.Observe.{CostParts, InputTokens, RequestRecord}
  alias Ixway.Pricing.BilledMode
  alias Ixway.Repo

  @ledger_table "ledger_rollups"
  @budget_table "budget_spend_rollups"

  ## Write side — called from the ledger writer, inside its pinned checkout

  @doc """
  Folds one commit batch into both rollup tables: at most two upsert
  statements per batch, regardless of batch size.

  `inserted` is the writer's `[{settlement, row}]` for rows that actually
  inserted — idempotent duplicates never reach this, so increments cannot
  double-count.
  """
  @spec apply_batch(inserted :: [{struct(), map()}]) :: :ok
  def apply_batch([]), do: :ok

  def apply_batch(inserted) do
    upsert_ledger(Enum.map(inserted, fn {_settlement, row} -> row end))
    upsert_budget(inserted)
    :ok
  end

  defp upsert_ledger(rows) do
    rollup_rows =
      rows
      |> Enum.group_by(fn row ->
        {beginning_of_hour(row.requested_at), row.resolved_model || "", row.backend_id || ""}
      end)
      |> Enum.map(fn {{bucket, model, backend}, bucket_rows} ->
        %{
          bucket_start: DateTime.truncate(bucket, :second),
          resolved_model: model,
          backend_id: backend,
          requests: length(bucket_rows),
          errors: Enum.count(bucket_rows, &(&1.status != "ok")),
          refused: Enum.count(bucket_rows, &refused?/1),
          unpriced: Enum.count(bucket_rows, & &1.unpriced),
          baseline_unpriced: Enum.count(bucket_rows, & &1.baseline_unpriced),
          interrupted: Enum.count(bucket_rows, & &1.interrupted),
          saving_rows: Enum.count(bucket_rows, & &1.saving_usd),
          token_rows: Enum.count(bucket_rows, &usage_tokens?/1),
          cost_usd: decimal_sum(bucket_rows, & &1.cost_usd),
          saving_usd: decimal_sum(bucket_rows, & &1.saving_usd),
          input_tokens: token_sum(bucket_rows, "input_tokens"),
          output_tokens: token_sum(bucket_rows, "output_tokens"),
          cache_read_tokens: token_sum(bucket_rows, "cache_read_tokens"),
          last_inserted_at: bucket_rows |> Enum.map(& &1.inserted_at) |> Enum.max(DateTime)
        }
        |> Map.merge(Sample.fold(bucket_rows))
        |> Map.merge(CostParts.fold(bucket_rows))
        |> Map.merge(InputTokens.fold(bucket_rows))
      end)

    Repo.insert_all(@ledger_table, rollup_rows,
      on_conflict: ledger_merge(),
      conflict_target: [:bucket_start, :resolved_model, :backend_id]
    )
  end

  # Additive merge: every counter and sum adds the incoming increment; the
  # watermark takes the newer of the two.
  defp ledger_merge do
    from(l in @ledger_table,
      update: [
        set: [
          requests: fragment("? + EXCLUDED.requests", l.requests),
          errors: fragment("? + EXCLUDED.errors", l.errors),
          refused: fragment("? + EXCLUDED.refused", l.refused),
          unpriced: fragment("? + EXCLUDED.unpriced", l.unpriced),
          baseline_unpriced: fragment("? + EXCLUDED.baseline_unpriced", l.baseline_unpriced),
          interrupted: fragment("? + EXCLUDED.interrupted", l.interrupted),
          saving_rows: fragment("? + EXCLUDED.saving_rows", l.saving_rows),
          token_rows: fragment("? + EXCLUDED.token_rows", l.token_rows),
          cost_usd: fragment("? + EXCLUDED.cost_usd", l.cost_usd),
          estimated_rows: fragment("? + EXCLUDED.estimated_rows", l.estimated_rows),
          estimated_cost_usd: fragment("? + EXCLUDED.estimated_cost_usd", l.estimated_cost_usd),
          policy_zero_rows: fragment("? + EXCLUDED.policy_zero_rows", l.policy_zero_rows),
          saving_usd: fragment("? + EXCLUDED.saving_usd", l.saving_usd),
          input_tokens: fragment("? + EXCLUDED.input_tokens", l.input_tokens),
          output_tokens: fragment("? + EXCLUDED.output_tokens", l.output_tokens),
          cache_read_tokens: fragment("? + EXCLUDED.cache_read_tokens", l.cache_read_tokens),
          # A bucket folded before these columns existed is NULL and stays
          # NULL: its earlier requests were never counted (`InputTokens`).
          total_input_tokens: fragment("? + EXCLUDED.total_input_tokens", l.total_input_tokens),
          uncached_input_tokens:
            fragment("? + EXCLUDED.uncached_input_tokens", l.uncached_input_tokens),
          cache_write_tokens: fragment("? + EXCLUDED.cache_write_tokens", l.cache_write_tokens),
          stream_speed_rows: fragment("? + EXCLUDED.stream_speed_rows", l.stream_speed_rows),
          stream_first_byte_ms:
            fragment("? + EXCLUDED.stream_first_byte_ms", l.stream_first_byte_ms),
          throughput_rows: fragment("? + EXCLUDED.throughput_rows", l.throughput_rows),
          throughput_tokens: fragment("? + EXCLUDED.throughput_tokens", l.throughput_tokens),
          throughput_seconds: fragment("? + EXCLUDED.throughput_seconds", l.throughput_seconds),
          unary_speed_rows: fragment("? + EXCLUDED.unary_speed_rows", l.unary_speed_rows),
          unary_duration_ms: fragment("? + EXCLUDED.unary_duration_ms", l.unary_duration_ms),
          last_inserted_at: fragment("GREATEST(?, EXCLUDED.last_inserted_at)", l.last_inserted_at)
        ]
      ]
    )
  end

  defp upsert_budget(inserted) do
    budget_rows =
      inserted
      |> Enum.flat_map(fn {settlement, row} ->
        key = settlement.envelope.key

        with %{budget_window: window} when is_binary(window) <- key,
             micro when micro > 0 <- Budget.to_micro(BilledMode.budget_usd(row)) do
          window_key = Budget.window_key_string(Budget.window_key(window, row.requested_at))
          [{{key.id, window_key}, micro}]
        else
          _unbudgeted_or_unpriced -> []
        end
      end)
      |> Enum.group_by(fn {key, _micro} -> key end, fn {_key, micro} -> micro end)
      |> Enum.map(fn {{key_id, window_key}, micros} ->
        %{
          virtual_key_id: Ecto.UUID.dump!(key_id),
          window_key: window_key,
          micro_usd: Enum.sum(micros)
        }
      end)

    if budget_rows != [] do
      Repo.insert_all(@budget_table, budget_rows,
        on_conflict:
          from(b in @budget_table,
            update: [set: [micro_usd: fragment("? + EXCLUDED.micro_usd", b.micro_usd)]]
          ),
        conflict_target: [:virtual_key_id, :window_key]
      )
    end

    :ok
  end

  ## Budget reads — the re-warm's point lookup and its self-healing seed

  @doc "The rolled-up spend for one {key, window}, or `:missing` when never seeded."
  @spec budget_spent_micro(key_id :: binary(), window_key :: String.t()) ::
          {:ok, non_neg_integer()} | :missing
  def budget_spent_micro(key_id, window_key) do
    query =
      from b in @budget_table,
        where: b.virtual_key_id == type(^key_id, :binary_id) and b.window_key == ^window_key,
        select: b.micro_usd

    case Repo.one(query) do
      nil -> :missing
      micro -> {:ok, micro}
    end
  end

  @doc "Spend for a group of keys in one serialized window; absent keys remain missing."
  @spec budget_spent_many(key_ids :: [binary()], window_key :: String.t()) :: map()
  def budget_spent_many(key_ids, window_key) do
    Repo.all(
      from b in @budget_table,
        where: b.virtual_key_id in type(^key_ids, {:array, :binary_id}),
        where: b.window_key == ^window_key,
        select: {type(b.virtual_key_id, Ecto.UUID), b.micro_usd}
    )
    |> Map.new()
  end

  @doc "Seeds a {key, window} rollup with an externally computed sum (warm's raw fallback)."
  @spec seed_budget_spend(key_id :: binary(), window_key :: String.t(), micro :: integer()) ::
          :ok
  def seed_budget_spend(key_id, window_key, micro) do
    seed_budget_spends([{key_id, window_key, micro}])
  end

  @doc "Seeds missing rollups in one insert without overwriting writer-owned increments."
  @spec seed_budget_spends(rows :: [{binary(), String.t(), non_neg_integer()}]) :: :ok
  def seed_budget_spends([]), do: :ok

  def seed_budget_spends(rows) do
    Repo.insert_all(
      @budget_table,
      Enum.map(rows, fn {key_id, window_key, micro} ->
        %{virtual_key_id: Ecto.UUID.dump!(key_id), window_key: window_key, micro_usd: micro}
      end),
      on_conflict: :nothing,
      conflict_target: [:virtual_key_id, :window_key]
    )

    :ok
  end

  ## Window reads — whole buckets plus a raw scan of the partial edge hour

  @doc """
  Every overview figure for one window, shaped exactly as the raw
  `Ixway.Observe.Ledger` queries shaped them, including the watermark.
  """
  @spec snapshot(from :: DateTime.t()) :: map()
  def snapshot(%DateTime{} = from) do
    %{
      summary: summary(from),
      hourly: hourly(from),
      models: by_model(from),
      watermark: watermark(from)
    }
  end

  @typedoc """
  How a window read is narrowed beyond its start (`Ixway.Observe.Slice`'s
  ledger lane): `buckets` is a `dynamic/2` over the rollup row — a model or
  backend clause spelled against the stored `''`-for-nil columns — and
  `edge` narrows the raw edge-hour query, which declares `as: :request`.
  Both default to no narrowing, so every existing caller reads as before.
  `repo_opts` (`summary/2` only) are passed to that edge-hour read, so a
  caller can tag it with `telemetry_options`.
  """
  @type scope :: [
          buckets: Ecto.Query.dynamic_expr(),
          edge: (Ecto.Query.t() -> Ecto.Query.t()),
          repo_opts: keyword()
        ]

  @doc "Headline figures since `from` — bucket sums plus the edge hour."
  @spec summary(from :: DateTime.t(), scope :: scope()) :: map()
  def summary(%DateTime{} = from, scope \\ []) do
    edge_end = edge_end(from)
    edge = edge_summary(from, edge_end, scope)

    rolled =
      Repo.one(
        from(l in @ledger_table,
          where: l.bucket_start >= ^edge_end,
          where: ^buckets_scope(scope),
          select: %{
            requests: sum(l.requests),
            errors: sum(l.errors),
            refused: sum(l.refused),
            unpriced: sum(l.unpriced),
            baseline_unpriced: sum(l.baseline_unpriced),
            interrupted: sum(l.interrupted),
            saving_rows: sum(l.saving_rows),
            token_rows: sum(l.token_rows),
            cost_usd: sum(l.cost_usd),
            estimated_rows: sum(l.estimated_rows),
            estimated_cost_usd: sum(l.estimated_cost_usd),
            policy_zero_rows: sum(l.policy_zero_rows),
            saving_usd: sum(l.saving_usd),
            input_tokens: sum(l.input_tokens),
            output_tokens: sum(l.output_tokens),
            cache_read_tokens: sum(l.cache_read_tokens)
          }
        )
        |> select_merge(^InputTokens.bucket_sum_select())
      )

    requests = int(edge.requests) + int(rolled.requests)
    unpriced = int(edge.unpriced) + int(rolled.unpriced)
    priced = requests - unpriced
    saving_rows = int(edge.saving_rows) + int(rolled.saving_rows)
    token_rows = int(edge.token_rows) + int(rolled.token_rows)

    %{
      from: from,
      requests: requests,
      errors: int(edge.errors) + int(rolled.errors),
      refused: int(edge.refused) + int(rolled.refused),
      unpriced: unpriced,
      baseline_unpriced: int(edge.baseline_unpriced) + int(rolled.baseline_unpriced),
      interrupted: int(edge.interrupted) + int(rolled.interrupted),
      cost_usd: gated_decimal(priced, edge.cost_usd, rolled.cost_usd),
      saving_usd: gated_decimal(saving_rows, edge.saving_usd, rolled.saving_usd),
      input_tokens: gated_tokens(token_rows, edge.input_tokens, rolled.input_tokens),
      output_tokens: gated_tokens(token_rows, edge.output_tokens, rolled.output_tokens),
      cache_read_tokens:
        gated_tokens(token_rows, edge.cache_read_tokens, rolled.cache_read_tokens)
    }
    |> Map.merge(CostParts.sum([edge, rolled]))
    |> Map.merge(InputTokens.sum([edge, rolled]))
  end

  @doc "Requests per hour since `from`, zero-filled — bucket counts plus the edge hour."
  @spec hourly(from :: DateTime.t(), scope :: scope()) ::
          [%{at: DateTime.t(), count: non_neg_integer()}]
  def hourly(%DateTime{} = from, scope \\ []) do
    edge_end = edge_end(from)

    counted =
      Repo.all(
        from l in @ledger_table,
          where: l.bucket_start >= ^edge_end,
          where: ^buckets_scope(scope),
          group_by: l.bucket_start,
          select: {l.bucket_start, sum(l.requests)}
      )
      |> Map.new(fn {at, count} -> {at |> to_utc() |> DateTime.truncate(:second), int(count)} end)

    edge_count =
      Repo.aggregate(
        from(r in RequestRecord,
          as: :request,
          where: r.requested_at >= ^from and r.requested_at < ^edge_end
        )
        |> edge_scope(scope),
        :count
      )

    start = from |> DateTime.truncate(:second) |> beginning_of_hour()
    counted = if edge_count > 0, do: Map.put(counted, start, edge_count), else: counted
    hours = max(DateTime.diff(DateTime.utc_now(), start, :second) |> div(3600), 0)

    for offset <- 0..hours do
      at = DateTime.add(start, offset * 3600, :second)
      %{at: at, count: Map.get(counted, at, 0)}
    end
  end

  @doc "Spend and volume grouped by resolved model — bucket sums plus the edge hour."
  @spec by_model(from :: DateTime.t(), scope :: scope()) :: [map()]
  def by_model(%DateTime{} = from, scope \\ []) do
    edge_end = edge_end(from)

    rolled =
      Repo.all(
        from(l in @ledger_table,
          where: l.bucket_start >= ^edge_end,
          where: ^buckets_scope(scope),
          group_by: [l.resolved_model, l.backend_id],
          select: %{
            model: l.resolved_model,
            backend_id: l.backend_id,
            requests: sum(l.requests),
            unpriced: sum(l.unpriced),
            token_rows: sum(l.token_rows),
            cost_usd: sum(l.cost_usd),
            estimated_rows: sum(l.estimated_rows),
            estimated_cost_usd: sum(l.estimated_cost_usd),
            policy_zero_rows: sum(l.policy_zero_rows),
            input_tokens: sum(l.input_tokens),
            output_tokens: sum(l.output_tokens)
          }
        )
        |> select_merge(^InputTokens.bucket_sum_select())
      )

    edge =
      Repo.all(
        from(r in RequestRecord,
          as: :request,
          where: r.requested_at >= ^from and r.requested_at < ^edge_end,
          group_by: [r.resolved_model, r.backend_id],
          select: %{
            model: r.resolved_model,
            backend_id: r.backend_id,
            requests: count(r.id),
            unpriced: filter(count(r.id), r.unpriced),
            token_rows: filter(count(r.id), fragment("? \\? 'input_tokens'", r.usage)),
            cost_usd: sum(r.cost_usd),
            input_tokens: sum(fragment("(?->>'input_tokens')::bigint", r.usage)),
            output_tokens: sum(fragment("(?->>'output_tokens')::bigint", r.usage))
          }
        )
        |> select_merge(^CostParts.edge_select())
        |> select_merge(^InputTokens.edge_select())
        |> edge_scope(scope)
      )

    (rolled ++ edge)
    |> Enum.group_by(fn group -> {blank_to_nil(group.model), blank_to_nil(group.backend_id)} end)
    |> Enum.map(fn {{model, backend_id}, groups} ->
      requests = groups |> Enum.map(&int(&1.requests)) |> Enum.sum()
      unpriced = groups |> Enum.map(&int(&1.unpriced)) |> Enum.sum()
      token_rows = groups |> Enum.map(&int(&1.token_rows)) |> Enum.sum()

      %{
        model: model,
        backend_id: backend_id,
        requests: requests,
        unpriced: unpriced,
        cost_usd: gated_decimal(requests - unpriced, Enum.map(groups, & &1.cost_usd)),
        input_tokens: gated_tokens(token_rows, Enum.map(groups, & &1.input_tokens)),
        output_tokens: gated_tokens(token_rows, Enum.map(groups, & &1.output_tokens))
      }
      |> Map.merge(CostParts.sum(groups))
      |> Map.merge(InputTokens.sum(groups))
    end)
    |> Enum.sort_by(fn group -> {cost_sort(group.cost_usd), group.requests} end, :desc)
  end

  @doc """
  The resolved models the whole buckets since `from` have seen — an option
  list, read from the rollup alone. No edge-hour scan: a model that first
  appeared in the current partial hour is missing from the list until the
  hour closes, which an option list can bear and a fold-backed page's
  no-ledger-query mount cannot.
  """
  @spec models_seen(from :: DateTime.t()) :: [String.t()]
  def models_seen(%DateTime{} = from) do
    Repo.all(
      from l in @ledger_table,
        where: l.bucket_start >= ^from and l.resolved_model != "",
        distinct: true,
        order_by: l.resolved_model,
        select: l.resolved_model
    )
  end

  @doc "How many requests fall between two window starts."
  @spec expired_between(from :: DateTime.t(), to :: DateTime.t()) :: non_neg_integer()
  def expired_between(%DateTime{} = from, %DateTime{} = to) do
    interior_start = edge_end(from)
    interior_end = beginning_of_hour(to)

    if DateTime.compare(interior_start, interior_end) == :gt do
      # Both bounds inside one bucket: a single bounded raw count.
      raw_count(from, to)
    else
      interior =
        Repo.one(
          from l in @ledger_table,
            where: l.bucket_start >= ^interior_start and l.bucket_start < ^interior_end,
            select: sum(l.requests)
        )

      raw_count(from, interior_start) + int(interior) + raw_count(interior_end, to)
    end
  end

  @doc "The newest `inserted_at` the window's figures include."
  @spec watermark(from :: DateTime.t()) :: DateTime.t() | nil
  def watermark(%DateTime{} = from) do
    edge_end = edge_end(from)

    rolled =
      Repo.one(
        from l in @ledger_table,
          where: l.bucket_start >= ^edge_end,
          select: max(l.last_inserted_at)
      )
      |> to_utc()

    edge =
      Repo.one(
        from r in RequestRecord,
          where: r.requested_at >= ^from and r.requested_at < ^edge_end,
          select: max(r.inserted_at)
      )

    case {rolled, edge} do
      {nil, edge} -> edge
      {rolled, nil} -> rolled
      {rolled, edge} -> Enum.max([rolled, edge], DateTime)
    end
  end

  ## Audit invariant

  @doc """
  Findings where the hour buckets stop agreeing with the raw rows they were
  folded from.

  The buckets were introduced as a pure performance substitution — same
  figures, cheaper — and nothing checked that claim against a running
  deployment. A batch whose rollup upsert failed loses its increments loudly
  in the log and silently in every dashboard afterwards, which is precisely
  the shape of defect ADR-0015 exists for. `mix ixway.rollups.rebuild`
  repairs a drift; this is what notices one.
  """
  @spec conservation_findings(since :: DateTime.t() | nil) :: [String.t()]
  def conservation_findings(since \\ nil) do
    case since || Repo.one(from r in RequestRecord, select: min(r.requested_at)) do
      nil ->
        []

      %DateTime{} = from ->
        rolled = summary(from)

        raw =
          Repo.one(
            from(r in RequestRecord,
              as: :request,
              where: r.requested_at >= ^from,
              select: %{requests: count(r.id), cost_usd: sum(r.cost_usd)}
            )
            |> select_merge(
              ^%{
                refused: refused_count(),
                token_rows: token_rows_count()
              }
            )
            |> select_merge(^CostParts.edge_select())
            |> select_merge(^InputTokens.edge_select())
          )

        requests_finding(rolled, raw) ++
          refused_finding(rolled, raw) ++
          cost_finding(rolled, raw) ++
          cost_parts_finding(rolled, CostParts.sum([raw])) ++
          input_finding("ledger buckets", rolled, InputTokens.sum([raw]))
    end
  end

  defp requests_finding(%{requests: rolled}, %{requests: raw}) when rolled == raw, do: []

  defp requests_finding(%{requests: rolled}, %{requests: raw}) do
    ["ledger buckets report #{rolled} request(s); the raw ledger holds #{raw}"]
  end

  # The one expected cause: buckets written before refusals were counted,
  # which read zero until a rebuild. Anything else is a lost increment.
  defp refused_finding(%{refused: rolled}, %{refused: raw}) when rolled == raw, do: []

  defp refused_finding(%{refused: rolled}, %{refused: raw}) do
    [
      "ledger buckets count #{rolled} policy refusal(s); the raw ledger holds #{raw} " <>
        "(buckets written before refusals were counted read zero until the rollups are rebuilt)"
    ]
  end

  defp cost_finding(%{cost_usd: rolled}, %{cost_usd: raw}) do
    if decimals_equal?(rolled, raw) do
      []
    else
      ["ledger buckets report #{money(rolled)} spend; the raw ledger sums to #{money(raw)}"]
    end
  end

  # The one expected cause: buckets written before the parts were counted,
  # which read zero until a rebuild, so their estimates read as declared.
  defp cost_parts_finding(rolled, raw) do
    if rolled.estimated_rows == raw.estimated_rows and
         rolled.policy_zero_rows == raw.policy_zero_rows and
         Decimal.eq?(rolled.estimated_cost_usd, raw.estimated_cost_usd) do
      []
    else
      [
        "ledger buckets count #{rolled.estimated_rows} estimated request(s) " <>
          "(#{money(rolled.estimated_cost_usd)}) and #{rolled.policy_zero_rows} at $0.00 by policy; " <>
          "the raw ledger holds #{raw.estimated_rows} (#{money(raw.estimated_cost_usd)}) and " <>
          "#{raw.policy_zero_rows} (buckets written before these parts were counted read zero " <>
          "until the rollups are rebuilt)"
      ]
    end
  end

  @doc """
  The finding, if any, where rolled-up Input (`Ixway.Observe.InputTokens`)
  stops agreeing with the raw ledger's. `subject` names the rolled side
  ("ledger buckets", "spend by key"). Two expected causes, both repaired by
  a rebuild: buckets folded before the columns existed (reported as
  unknown), and increments a node on the previous release upserted without
  them during a rolling deploy (a short total).
  """
  @spec input_finding(subject :: String.t(), rolled :: map(), raw :: map()) :: [String.t()]
  def input_finding(subject, rolled, raw) do
    columns = InputTokens.columns()
    unknown = int(Map.get(rolled, :input_unknown_rows))

    cond do
      unknown > 0 ->
        [
          "#{subject} hold #{unknown} usage-reporting request(s) in hours folded before " <>
            "Input was recorded, so Input reads unknown for any window that includes them " <>
            "until the rollups are rebuilt"
        ]

      Enum.all?(columns, &tokens_equal?(Map.get(rolled, &1), Map.get(raw, &1))) ->
        []

      true ->
        [
          "#{subject} report Input #{tokens(rolled.total_input_tokens)} " <>
            "(uncached #{tokens(rolled.uncached_input_tokens)}, cache write " <>
            "#{tokens(rolled.cache_write_tokens)}); the raw ledger sums to " <>
            "#{tokens(raw.total_input_tokens)} (uncached #{tokens(raw.uncached_input_tokens)}, " <>
            "cache write #{tokens(raw.cache_write_tokens)}) (increments written by a node on " <>
            "an earlier release are missing until the rollups are rebuilt)"
        ]
    end
  end

  defp tokens_equal?(a, b), do: is_nil(a) == is_nil(b) and int(a) == int(b)

  defp tokens(nil), do: "unknown"
  defp tokens(value), do: Integer.to_string(int(value))

  defp decimals_equal?(nil, nil), do: true
  defp decimals_equal?(%Decimal{} = a, %Decimal{} = b), do: Decimal.compare(a, b) == :eq
  defp decimals_equal?(_a, _b), do: false

  defp money(nil), do: "nothing priced"
  defp money(%Decimal{} = value), do: "$" <> Decimal.to_string(value, :normal)

  ## Rebuild — drift repair, shared by `mix ixway.rollups.rebuild`

  @doc """
  Re-derives `ledger_rollups` from raw rows and clears the budget rollups
  (the budget re-warm re-seeds those lazily). Not for the request path.

  Also how buckets written before the `refused` counter, the cost parts or
  the Input columns existed get them counted.
  """
  # Sobelow's SQL.Query check flags any Repo.query!; the statement here is a
  # constant (a private zero-arg function whose only interpolation is
  # `refused_sql/0`, another constant, with the refusal dimensions bound as a
  # parameter) and no user input comes anywhere near it — the migration's
  # backfill SQL plus the `refused` counter added after it, and
  # `Ixway.Latency.Sample.rollup_columns_sql/0`, also a constant.
  # sobelow_skip ["SQL.Query"]
  @spec rebuild() :: :ok
  def rebuild do
    Repo.transaction(fn ->
      Repo.delete_all(from(l in @ledger_table))
      Repo.query!(backfill_sql(), [Refusal.dimensions()])
    end)

    Repo.delete_all(from(b in @budget_table))
    :ok
  end

  # `$1` is `Refusal.dimensions/0`: the refusal test is `refused_count/0`'s,
  # bound as a parameter rather than spelled a third time.
  defp backfill_sql do
    """
    INSERT INTO ledger_rollups (
      bucket_start, resolved_model, backend_id,
      requests, errors, refused, unpriced, baseline_unpriced, interrupted,
      saving_rows, token_rows,
      cost_usd, saving_usd, input_tokens, output_tokens, cache_read_tokens,
      last_inserted_at, #{Enum.join(Sample.columns(), ", ")},
      #{Enum.join(CostParts.columns(), ", ")},
      #{Enum.join(InputTokens.columns(), ", ")}
    )
    SELECT
      date_trunc('hour', requested_at),
      COALESCE(resolved_model, ''),
      COALESCE(backend_id, ''),
      count(id),
      count(id) FILTER (WHERE status <> 'ok'),
      #{refused_sql()},
      count(id) FILTER (WHERE unpriced),
      count(id) FILTER (WHERE baseline_unpriced),
      count(id) FILTER (WHERE interrupted),
      count(id) FILTER (WHERE saving_usd IS NOT NULL),
      count(id) FILTER (WHERE usage ? 'input_tokens'),
      COALESCE(sum(cost_usd), 0),
      COALESCE(sum(saving_usd), 0),
      COALESCE(sum((usage->>'input_tokens')::bigint), 0),
      COALESCE(sum((usage->>'output_tokens')::bigint), 0),
      COALESCE(sum((usage->>'cache_read_tokens')::bigint), 0),
      max(inserted_at),
      #{Sample.rollup_columns_sql()},
      #{CostParts.rollup_columns_sql()},
      #{InputTokens.rollup_columns_sql()}
    FROM gateway_requests
    GROUP BY 1, 2, 3
    """
  end

  ## The refusal count, spelled for SQL

  @doc """
  The number of policy refusals among a query's `:request` rows:
  `Ixway.Gateway.Refusal.refused?/2` spelled in SQL, as an aggregate for
  `select_merge(query, ^%{refused: refused_count()})` — Ecto takes a dynamic
  only in a map interpolated at the root of a select.

  Every raw read that counts `refused` beside `errors` — this module's edge
  hour, `Ixway.Observe.Spend`'s, and `Ixway.Observe.Slice`'s filtered reads —
  takes it from here, so the edge hour and the buckets agree on what a
  refusal is.
  """
  @spec refused_count() :: Ecto.Query.dynamic_expr()
  def refused_count do
    dimensions = Refusal.dimensions()

    dynamic(
      [request: r],
      filter(
        count(r.id),
        r.status == "gateway_error" and
          fragment("(?->>'dimension')", r.error) in ^dimensions
      )
    )
  end

  @doc """
  The same count as a raw-SQL select expression over `gateway_requests`,
  for the rebuild statements. The refusal dimensions are its first bound
  parameter, `$1`; the caller passes `Ixway.Gateway.Refusal.dimensions/0`.
  """
  @spec refused_sql() :: String.t()
  def refused_sql,
    do: "count(id) FILTER (WHERE status = 'gateway_error' AND error->>'dimension' = ANY($1))"

  defp refused?(row), do: Refusal.refused?(row.status, Map.get(row, :error))

  # The rows that reported an input meter, as every token gate counts them.
  defp token_rows_count,
    do: dynamic([request: r], filter(count(r.id), fragment("? \\? 'input_tokens'", r.usage)))

  ## Edge-hour raw queries

  # The first bucket of a window is partial — `from` can fall mid-hour — so
  # it is the one interval still read from raw rows, bounded to at most one
  # hour of traffic whatever the window size.
  defp edge_end(from) do
    from
    |> DateTime.truncate(:second)
    |> beginning_of_hour()
    |> DateTime.add(3600, :second)
  end

  defp edge_summary(from, edge_end, scope) do
    Repo.one(
      from(r in RequestRecord,
        as: :request,
        where: r.requested_at >= ^from and r.requested_at < ^edge_end,
        select: %{
          requests: count(r.id),
          errors: filter(count(r.id), r.status != "ok"),
          unpriced: filter(count(r.id), r.unpriced),
          baseline_unpriced: filter(count(r.id), r.baseline_unpriced),
          interrupted: filter(count(r.id), r.interrupted),
          saving_rows: filter(count(r.id), not is_nil(r.saving_usd)),
          token_rows: filter(count(r.id), fragment("? \\? 'input_tokens'", r.usage)),
          cost_usd: sum(r.cost_usd),
          saving_usd: sum(r.saving_usd),
          input_tokens: sum(fragment("(?->>'input_tokens')::bigint", r.usage)),
          output_tokens: sum(fragment("(?->>'output_tokens')::bigint", r.usage)),
          cache_read_tokens: sum(fragment("(?->>'cache_read_tokens')::bigint", r.usage))
        }
      )
      |> select_merge(^%{refused: refused_count()})
      |> select_merge(^CostParts.edge_select())
      |> select_merge(^InputTokens.edge_select())
      |> edge_scope(scope),
      Keyword.get(scope, :repo_opts, [])
    )
  end

  defp buckets_scope(scope), do: Keyword.get(scope, :buckets, true)

  defp edge_scope(query, scope) do
    case Keyword.get(scope, :edge) do
      nil -> query
      narrow when is_function(narrow, 1) -> narrow.(query)
    end
  end

  defp raw_count(from, to) do
    if DateTime.compare(from, to) == :lt do
      Repo.aggregate(
        where(RequestRecord, [r], r.requested_at >= ^from and r.requested_at < ^to),
        :count
      )
    else
      0
    end
  end

  # Schemaless reads of `timestamp` columns come back naive; every value in
  # these tables is UTC by construction (the writer buckets in UTC).
  defp to_utc(nil), do: nil
  defp to_utc(%DateTime{} = at), do: at
  defp to_utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  ## Nil-preserving arithmetic

  defp int(nil), do: 0
  defp int(value) when is_integer(value), do: value
  defp int(%Decimal{} = value), do: Decimal.to_integer(value)

  defp usage_tokens?(%{usage: %{} = usage}), do: Map.has_key?(usage, "input_tokens")
  defp usage_tokens?(_row), do: false

  defp decimal_sum(rows, fun) do
    rows
    |> Enum.map(fun)
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
  end

  defp token_sum(rows, key) do
    rows
    |> Enum.map(fn row -> (row.usage || %{})[key] end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sum()
  end

  defp gated_decimal(contributing, a, b), do: gated_decimal(contributing, [a, b])

  defp gated_decimal(contributing, _values) when contributing <= 0, do: nil

  defp gated_decimal(_contributing, values) do
    values
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
  end

  # Token sums came back from the raw queries as Decimals (Postgres sums
  # bigint into numeric), and every consumer was built against that shape —
  # so the merged sums stay Decimal, not bare integers.
  defp gated_tokens(contributing, a, b), do: gated_tokens(contributing, [a, b])

  defp gated_tokens(contributing, _values) when contributing <= 0, do: nil

  defp gated_tokens(_contributing, values) do
    values |> Enum.map(&int/1) |> Enum.sum() |> Decimal.new()
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  # Sort key only, never accounting — float precision is fine for ordering.
  defp cost_sort(nil), do: -1.0
  defp cost_sort(%Decimal{} = value), do: Decimal.to_float(value)
end
