defmodule Ixway.Observe.Spend do
  @moduledoc """
  Spend sliced by key, user, model and backend — and the invariant that keeps
  those slices honest.

  The original derivation could answer "spend by model and backend". The CFO
  question is narrower and harder: *whose* spend, against *whose* budget.
  `account_uuid` is recorded on every request precisely because it is
  capture-intrinsic — with raw capture off, the body that asserted it is gone
  afterwards and no backfill can recover it.

  ## Conservation is the point, not a side effect

  Every slice of a window must sum to that window's ledger total. A report
  that slices spend four ways and produces four different totals is worse than
  no report: each number is individually plausible and collectively they prove
  the system cannot count. So `spend_rollups` is written from the same commit
  batch as the ledger rows, one bucket row per dimension per request, and
  `conservation_findings/1` re-checks the identity against raw rows as an
  audit invariant (ADR-0015) — not only as a unit test.

  The load-bearing consequence: a request that carried no key, or no user,
  still lands in those dimensions under an **unattributed** bucket. Dropping
  it would make the user slice smaller than the invoice, which is the failure
  mode a spend dashboard cannot recover trust from. Absence is reported, never
  omitted — the same posture `UNPRICED` takes toward cost.

  ## Shape and cost

  The table is tall rather than wide: `{bucket_start, dimension,
  dimension_value}`, so adding a dimension costs `hour × values` rows instead
  of multiplying the compound key of `ledger_rollups`. Reads sum whole buckets
  and raw-scan only the partial edge hour, exactly as `Ixway.Observe.Rollups`
  does, so a window read stays exact for arbitrary starts while its cost stops
  growing with ledger size.

  Nil is not zero here either: the row counters (`saving_rows`,
  `baseline_rows`, `token_rows`, and `requests - unpriced`) let a merged
  window report `nil` exactly when no contributing row existed.

  `refused` is the part of `errors` the gateway refused by its own policy,
  counted exactly as `Ixway.Observe.Rollups` counts it and with the same
  history rule: buckets written before the counter existed read zero until
  the rollups are rebuilt.

  Input (`total_input_tokens`, with `uncached_input_tokens` and
  `cache_write_tokens`) is folded, merged and gated by
  `Ixway.Observe.InputTokens`: buckets written before those columns existed
  are NULL, and a slice that includes a usage-reporting request in one reads
  all three as `nil` (counted in `input_unknown_rows`) until the rollups are
  rebuilt, never a partial sum.
  """

  import Ecto.Query
  import Ixway.Observe.Coerce, only: [beginning_of_hour: 1]

  alias Ixway.Gateway.{Budget, Key, Refusal}
  alias Ixway.Observe.{CostParts, InputTokens, RequestRecord, Rollups}
  alias Ixway.Pricing.UndeclaredPrice
  alias Ixway.Repo

  @table "spend_rollups"

  # Four blank components: no key, no account, no asserted user, no application.
  @blank_identity "|||"

  # The dimension name as stored, the ledger column it slices, and the SQL
  # expression the rebuild groups by. One list so the write side, the read
  # side and the rebuild cannot disagree about what a dimension is.
  #
  # `identity` stores `v2:project|key_id|account_uuid|asserted_user|application`
  # (blank claims allowed), freezing the occurrence's project alongside every
  # claim `Ixway.Org.resolve/2` reads. It carries raw claims, not a principal, so
  # resolution can re-attribute history at read time when an operator
  # corrects a mapping — a rollup row is never rewritten for that.
  # `identity_value/5` and `@identity_sql` encode that version; the edge hour
  # groups by the same expression. `identity_value/4` retains legacy decoding
  # compatibility. Unknown historical project custody stays unattributed.
  @identity_sql "ixway_reporting_identity(project_id, virtual_key_id, account_uuid, asserted_user, application_name)"

  @dimensions [
    {:key, "key", :virtual_key_id, "COALESCE(virtual_key_id::text, '')"},
    {:user, "user", :account_uuid, "COALESCE(account_uuid, '')"},
    {:model, "model", :resolved_model, "COALESCE(resolved_model, '')"},
    {:backend, "backend", :backend_id, "COALESCE(backend_id, '')"},
    {:identity, "identity", :identity, @identity_sql}
  ]

  @type dimension :: :key | :user | :model | :backend | :identity

  # `input_tokens` in a bucket or slice is the providers' raw input meters
  # summed as reported — not Input — and `cache_read_tokens` overlaps it for
  # OpenAI-style rows; `total_input_tokens` is Input. See "Token figures" in
  # `Ixway.Observe.Rollups`. A bucket's Input columns are nil when it was
  # folded before they existed; its `input_unknown_rows` then counts its
  # usage-reporting requests.
  @type bucket :: %{
          bucket_start: DateTime.t(),
          value: String.t() | nil,
          requests: non_neg_integer(),
          errors: non_neg_integer(),
          refused: non_neg_integer(),
          unpriced: non_neg_integer(),
          baseline_unpriced: non_neg_integer(),
          interrupted: non_neg_integer(),
          saving_rows: non_neg_integer(),
          baseline_rows: non_neg_integer(),
          token_rows: non_neg_integer(),
          cost_usd: Decimal.t() | nil,
          estimated_rows: non_neg_integer(),
          estimated_cost_usd: Decimal.t(),
          policy_zero_rows: non_neg_integer(),
          saving_usd: Decimal.t() | nil,
          baseline_cost_usd: Decimal.t() | nil,
          input_tokens: Decimal.t() | integer() | nil,
          output_tokens: Decimal.t() | integer() | nil,
          cache_read_tokens: Decimal.t() | integer() | nil,
          total_input_tokens: Decimal.t() | integer() | nil,
          uncached_input_tokens: Decimal.t() | integer() | nil,
          cache_write_tokens: Decimal.t() | integer() | nil,
          input_unknown_rows: non_neg_integer()
        }

  @type slice :: %{
          dimension: dimension(),
          value: String.t() | nil,
          label: String.t(),
          requests: non_neg_integer(),
          errors: non_neg_integer(),
          refused: non_neg_integer(),
          unpriced: non_neg_integer(),
          baseline_unpriced: non_neg_integer(),
          interrupted: non_neg_integer(),
          cost_usd: Decimal.t() | nil,
          estimated_rows: non_neg_integer(),
          estimated_cost_usd: Decimal.t(),
          policy_zero_rows: non_neg_integer(),
          saving_usd: Decimal.t() | nil,
          baseline_cost_usd: Decimal.t() | nil,
          input_tokens: Decimal.t() | nil,
          output_tokens: Decimal.t() | nil,
          cache_read_tokens: Decimal.t() | nil,
          total_input_tokens: Decimal.t() | nil,
          uncached_input_tokens: Decimal.t() | nil,
          cache_write_tokens: Decimal.t() | nil,
          input_unknown_rows: non_neg_integer()
        }

  @type burndown_row :: %{
          key_id: String.t(),
          name: String.t(),
          owner: %{id: String.t(), name: String.t()} | nil,
          window: String.t(),
          window_start: DateTime.t(),
          budget_usd: Decimal.t(),
          spent_usd: Decimal.t(),
          remaining_usd: Decimal.t(),
          estimated_usd: Decimal.t() | nil,
          fraction: float()
        }

  @doc "Every dimension spend can be sliced by, in display order."
  @spec dimensions() :: [dimension()]
  def dimensions, do: Enum.map(@dimensions, fn {atom, _name, _column, _sql} -> atom end)

  ## Write side — called from the ledger writer, inside its pinned checkout

  @doc """
  Folds one commit batch into every dimension: four upserts per batch,
  regardless of batch size.

  `inserted` is the writer's `[{settlement, row}]` for rows that actually
  inserted, so an idempotent duplicate cannot double-count.
  """
  @spec apply_batch(inserted :: [{struct(), map()}]) :: :ok
  def apply_batch([]), do: :ok

  def apply_batch(inserted) do
    rows = Enum.map(inserted, fn {_settlement, row} -> row end)

    for {atom, name, _column, _sql} <- @dimensions do
      upsert(rows, atom, name)
    end

    :ok
  end

  defp upsert(rows, dimension, name) do
    bucket_rows =
      rows
      |> Enum.group_by(fn row ->
        {beginning_of_hour(row.requested_at), dimension_value(dimension, row)}
      end)
      |> Enum.map(fn {{bucket, value}, bucket_rows} ->
        %{
          bucket_start: DateTime.truncate(bucket, :second),
          dimension: name,
          dimension_value: value,
          requests: length(bucket_rows),
          errors: Enum.count(bucket_rows, &(&1.status != "ok")),
          refused: Enum.count(bucket_rows, &Refusal.refused?(&1.status, Map.get(&1, :error))),
          unpriced: Enum.count(bucket_rows, & &1.unpriced),
          baseline_unpriced: Enum.count(bucket_rows, & &1.baseline_unpriced),
          interrupted: Enum.count(bucket_rows, & &1.interrupted),
          saving_rows: Enum.count(bucket_rows, & &1.saving_usd),
          baseline_rows: Enum.count(bucket_rows, & &1.baseline_cost_usd),
          token_rows: Enum.count(bucket_rows, &usage_tokens?/1),
          cost_usd: decimal_sum(bucket_rows, & &1.cost_usd),
          saving_usd: decimal_sum(bucket_rows, & &1.saving_usd),
          baseline_cost_usd: decimal_sum(bucket_rows, & &1.baseline_cost_usd),
          input_tokens: token_sum(bucket_rows, "input_tokens"),
          output_tokens: token_sum(bucket_rows, "output_tokens"),
          cache_read_tokens: token_sum(bucket_rows, "cache_read_tokens"),
          last_inserted_at: bucket_rows |> Enum.map(& &1.inserted_at) |> Enum.max(DateTime)
        }
        |> Map.merge(CostParts.fold(bucket_rows))
        |> Map.merge(InputTokens.fold(bucket_rows))
      end)

    Repo.insert_all(@table, bucket_rows,
      on_conflict: merge(),
      conflict_target: [:bucket_start, :dimension, :dimension_value]
    )
  end

  # The ledger row carries a dumped 16-byte key id; the bucket stores the
  # readable form so a slice can be joined back to `virtual_keys` without the
  # reader knowing how Ecto packs a binary id.
  defp dimension_value(:key, %{virtual_key_id: nil}), do: ""
  defp dimension_value(:key, %{virtual_key_id: id}), do: Ecto.UUID.load!(id)
  defp dimension_value(:user, row), do: row.account_uuid || ""
  defp dimension_value(:model, row), do: row.resolved_model || ""
  defp dimension_value(:backend, row), do: row.backend_id || ""

  defp dimension_value(:identity, row),
    do:
      identity_value(
        row.project_id && Ecto.UUID.load!(row.project_id),
        dimension_value(:key, row),
        row.account_uuid,
        row.asserted_user,
        row.application_name
      )

  @doc """
  The legacy identity value for a readable key id, a Claude Code account,
  a client-asserted user and an application name:
  `key|account|user|application`. Blank in, blank out, so a request that
  carried nothing lands under `#{@blank_identity}`, which reads back as
  unattributed. New occurrences use `identity_value/5` to freeze their project.
  `Ixway.Org.parse_identity/1` decodes both versions.
  """
  @spec identity_value(
          key_id :: String.t() | nil,
          account_uuid :: String.t() | nil,
          asserted_user :: String.t() | nil,
          application :: String.t() | nil
        ) :: String.t()
  def identity_value(key_id, account_uuid, asserted_user, application),
    do: "#{key_id || ""}|#{account_uuid || ""}|#{asserted_user || ""}|#{application || ""}"

  @doc "A versioned reporting identity bound to the occurrence's stored project, never its current key placement."
  @spec identity_value(
          project_id :: String.t() | nil,
          key_id :: String.t() | nil,
          account_uuid :: String.t() | nil,
          asserted_user :: String.t() | nil,
          application :: String.t() | nil
        ) :: String.t()
  def identity_value(project_id, key_id, account_uuid, asserted_user, application) do
    value = identity_value(key_id, account_uuid, asserted_user, application)
    if value == @blank_identity, do: value, else: "v2:#{project_id || "unknown"}|#{value}"
  end

  @doc "The composite of a request that carried no identity at all."
  @spec blank_identity() :: String.t()
  def blank_identity, do: @blank_identity

  defp merge do
    from(s in @table,
      update: [
        set: [
          requests: fragment("? + EXCLUDED.requests", s.requests),
          errors: fragment("? + EXCLUDED.errors", s.errors),
          refused: fragment("? + EXCLUDED.refused", s.refused),
          unpriced: fragment("? + EXCLUDED.unpriced", s.unpriced),
          baseline_unpriced: fragment("? + EXCLUDED.baseline_unpriced", s.baseline_unpriced),
          interrupted: fragment("? + EXCLUDED.interrupted", s.interrupted),
          saving_rows: fragment("? + EXCLUDED.saving_rows", s.saving_rows),
          baseline_rows: fragment("? + EXCLUDED.baseline_rows", s.baseline_rows),
          token_rows: fragment("? + EXCLUDED.token_rows", s.token_rows),
          cost_usd: fragment("? + EXCLUDED.cost_usd", s.cost_usd),
          estimated_rows: fragment("? + EXCLUDED.estimated_rows", s.estimated_rows),
          estimated_cost_usd: fragment("? + EXCLUDED.estimated_cost_usd", s.estimated_cost_usd),
          policy_zero_rows: fragment("? + EXCLUDED.policy_zero_rows", s.policy_zero_rows),
          saving_usd: fragment("? + EXCLUDED.saving_usd", s.saving_usd),
          baseline_cost_usd: fragment("? + EXCLUDED.baseline_cost_usd", s.baseline_cost_usd),
          input_tokens: fragment("? + EXCLUDED.input_tokens", s.input_tokens),
          output_tokens: fragment("? + EXCLUDED.output_tokens", s.output_tokens),
          cache_read_tokens: fragment("? + EXCLUDED.cache_read_tokens", s.cache_read_tokens),
          # NULL (folded before the column existed) stays NULL: `InputTokens`.
          total_input_tokens: fragment("? + EXCLUDED.total_input_tokens", s.total_input_tokens),
          uncached_input_tokens:
            fragment("? + EXCLUDED.uncached_input_tokens", s.uncached_input_tokens),
          cache_write_tokens: fragment("? + EXCLUDED.cache_write_tokens", s.cache_write_tokens),
          last_inserted_at: fragment("GREATEST(?, EXCLUDED.last_inserted_at)", s.last_inserted_at)
        ]
      ]
    )
  end

  ## Read side

  @doc """
  Spend for one dimension since `from`, ordered by cost with unpriced-only
  slices last.

  An absent value — no key, no user, no resolved model, no backend — comes
  back as `value: nil` labelled "unattributed", never omitted. That is what
  makes the slice conserve.
  """
  @spec by_dimension(dimension :: dimension(), from :: DateTime.t()) :: [slice()]
  def by_dimension(dimension, %DateTime{} = from) do
    {_atom, name, _column, _sql} = fetch_dimension!(dimension)
    edge_end = edge_end(from)

    (bucket_rows(name, edge_end) ++ edge_rows(dimension, from, edge_end))
    |> Enum.group_by(&blank_to_nil(&1.value))
    |> Enum.map(fn {value, groups} -> merge_groups(dimension, value, groups) end)
    |> label(dimension)
    |> sort_slices()
  end

  @doc """
  Orders slices by spend, with unpriced-only slices last.

  Public because `Ixway.Observe.Overview` folds these dimensions live and has
  to place a folded slice exactly where the next reconcile would put it —
  otherwise a row visibly jumps every fifteen seconds. One ordering, one
  definition.
  """
  @spec sort_slices(slices :: [map()]) :: [map()]
  def sort_slices(slices) do
    Enum.sort_by(slices, fn slice -> {cost_sort(slice.cost_usd), slice.requests} end, :desc)
  end

  @doc """
  The same read as `by_dimension/2`, kept per hour bucket instead of
  merged: whole buckets from the rollup plus the partial edge hour from raw
  rows, the latter stamped with its hour's start. Raw sums with their row
  counters — the caller applies the nil semantics when it folds.

  This exists for `Ixway.Org.spend/2`, which has to place each hour in the
  unit its principal was in *at that hour*; a merged slice has no hour
  left to place — and for `Ixway.Observe.Slice`'s spend lane, which folds
  a filtered Spend page's headline figures from the identity partition, so
  every counter the headline states rides along.
  """
  @spec buckets(dimension :: dimension(), from :: DateTime.t()) :: [bucket()]
  def buckets(dimension, %DateTime{} = from) do
    {_atom, name, _column, _sql} = fetch_dimension!(dimension)
    edge_end = edge_end(from)
    edge_start = DateTime.add(edge_end, -3600, :second)

    whole =
      Repo.all(
        from(s in @table,
          where: s.dimension == ^name and s.bucket_start >= ^edge_end,
          select: %{
            bucket_start: type(s.bucket_start, :utc_datetime_usec),
            value: s.dimension_value,
            requests: s.requests,
            errors: s.errors,
            refused: s.refused,
            unpriced: s.unpriced,
            baseline_unpriced: s.baseline_unpriced,
            interrupted: s.interrupted,
            saving_rows: s.saving_rows,
            baseline_rows: s.baseline_rows,
            token_rows: s.token_rows,
            cost_usd: s.cost_usd,
            estimated_rows: s.estimated_rows,
            estimated_cost_usd: s.estimated_cost_usd,
            policy_zero_rows: s.policy_zero_rows,
            saving_usd: s.saving_usd,
            baseline_cost_usd: s.baseline_cost_usd,
            input_tokens: s.input_tokens,
            output_tokens: s.output_tokens,
            cache_read_tokens: s.cache_read_tokens
          }
        )
        |> select_merge(^InputTokens.bucket_row_select())
      )

    edge =
      Enum.map(edge_rows(dimension, from, edge_end), fn row ->
        row
        |> Map.take([
          :value,
          :requests,
          :errors,
          :refused,
          :unpriced,
          :baseline_unpriced,
          :interrupted,
          :saving_rows,
          :baseline_rows,
          :token_rows,
          :cost_usd,
          :estimated_rows,
          :estimated_cost_usd,
          :policy_zero_rows,
          :saving_usd,
          :baseline_cost_usd,
          :input_tokens,
          :output_tokens,
          :cache_read_tokens,
          :total_input_tokens,
          :uncached_input_tokens,
          :cache_write_tokens
        ])
        |> Map.put(:input_unknown_rows, 0)
        |> Map.put(:bucket_start, edge_start)
      end)

    Enum.map(whole ++ edge, &%{&1 | value: blank_to_nil(&1.value)})
  end

  defp bucket_rows(name, edge_end) do
    Repo.all(
      from(s in @table,
        where: s.dimension == ^name and s.bucket_start >= ^edge_end,
        group_by: s.dimension_value,
        select: %{
          value: s.dimension_value,
          requests: sum(s.requests),
          errors: sum(s.errors),
          refused: sum(s.refused),
          unpriced: sum(s.unpriced),
          baseline_unpriced: sum(s.baseline_unpriced),
          interrupted: sum(s.interrupted),
          saving_rows: sum(s.saving_rows),
          baseline_rows: sum(s.baseline_rows),
          token_rows: sum(s.token_rows),
          cost_usd: sum(s.cost_usd),
          estimated_rows: sum(s.estimated_rows),
          estimated_cost_usd: sum(s.estimated_cost_usd),
          policy_zero_rows: sum(s.policy_zero_rows),
          saving_usd: sum(s.saving_usd),
          baseline_cost_usd: sum(s.baseline_cost_usd),
          input_tokens: sum(s.input_tokens),
          output_tokens: sum(s.output_tokens),
          cache_read_tokens: sum(s.cache_read_tokens)
        }
      )
      |> select_merge(^InputTokens.bucket_sum_select())
    )
  end

  # The first bucket of a window is partial — `from` can fall mid-hour — so it
  # is the one interval still read from raw rows, bounded to at most an hour of
  # traffic whatever the window size.
  defp edge_rows(:key, from, edge_end) do
    from
    |> edge_query(edge_end)
    |> group_by([r], r.virtual_key_id)
    |> select_merge([r], %{value: type(r.virtual_key_id, Ecto.UUID)})
    |> Repo.all()
  end

  # The composite has no column of its own; the edge hour groups by the same
  # expression the rebuild stores, so the two halves of a window agree
  # byte-for-byte on what an identity is.
  defp edge_rows(:identity, from, edge_end) do
    from
    |> edge_query(edge_end)
    |> group_by(
      [r],
      fragment(
        "ixway_reporting_identity(?, ?, ?, ?, ?)",
        r.project_id,
        r.virtual_key_id,
        r.account_uuid,
        r.asserted_user,
        r.application_name
      )
    )
    |> select_merge([r], %{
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
    |> Repo.all()
  end

  defp edge_rows(dimension, from, edge_end) do
    {_atom, _name, column, _sql} = fetch_dimension!(dimension)

    from
    |> edge_query(edge_end)
    |> group_by([r], field(r, ^column))
    |> select_merge([r], %{value: field(r, ^column)})
    |> Repo.all()
  end

  defp edge_query(from, edge_end) do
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
        baseline_rows: filter(count(r.id), not is_nil(r.baseline_cost_usd)),
        token_rows: filter(count(r.id), fragment("? \\? 'input_tokens'", r.usage)),
        cost_usd: sum(r.cost_usd),
        saving_usd: sum(r.saving_usd),
        baseline_cost_usd: sum(r.baseline_cost_usd),
        input_tokens: sum(fragment("(?->>'input_tokens')::bigint", r.usage)),
        output_tokens: sum(fragment("(?->>'output_tokens')::bigint", r.usage)),
        cache_read_tokens: sum(fragment("(?->>'cache_read_tokens')::bigint", r.usage))
      }
    )
    |> select_merge(^%{refused: Rollups.refused_count()})
    |> select_merge(^CostParts.edge_select())
    |> select_merge(^InputTokens.edge_select())
  end

  defp merge_groups(dimension, value, groups) do
    requests = sum_int(groups, :requests)
    unpriced = sum_int(groups, :unpriced)
    saving_rows = sum_int(groups, :saving_rows)
    baseline_rows = sum_int(groups, :baseline_rows)
    token_rows = sum_int(groups, :token_rows)

    %{
      dimension: dimension,
      value: value,
      label: nil,
      requests: requests,
      errors: sum_int(groups, :errors),
      refused: sum_int(groups, :refused),
      unpriced: unpriced,
      baseline_unpriced: sum_int(groups, :baseline_unpriced),
      interrupted: sum_int(groups, :interrupted),
      cost_usd: gated_decimal(requests - unpriced, groups, :cost_usd),
      saving_usd: gated_decimal(saving_rows, groups, :saving_usd),
      baseline_cost_usd: gated_decimal(baseline_rows, groups, :baseline_cost_usd),
      input_tokens: gated_tokens(token_rows, groups, :input_tokens),
      output_tokens: gated_tokens(token_rows, groups, :output_tokens),
      cache_read_tokens: gated_tokens(token_rows, groups, :cache_read_tokens)
    }
    |> Map.merge(CostParts.sum(groups))
    |> Map.merge(InputTokens.sum(groups))
  end

  # A key id is not a name anyone can read, so the key dimension resolves its
  # labels in one query over a table with as many rows as the deployment has
  # keys. Every other dimension already stores its own label.
  defp label(slices, :key) do
    ids = for %{value: value} <- slices, is_binary(value), do: value

    names =
      Repo.all(from k in Key, where: k.id in ^ids, select: {k.id, k.name})
      |> Map.new()

    Enum.map(slices, fn slice ->
      %{slice | label: Map.get(names, slice.value) || unattributed_label(slice.value)}
    end)
  end

  defp label(slices, _dimension) do
    Enum.map(slices, fn slice -> %{slice | label: slice.value || "unattributed"} end)
  end

  # A key id with no row behind it is a revoked-and-deleted key, not an absent
  # one; saying so beats printing a bare UUID or, worse, folding it in with
  # traffic that genuinely carried no key.
  defp unattributed_label(nil), do: "unattributed"
  defp unattributed_label(id), do: "deleted key " <> String.slice(id, 0, 8)

  ## Budget burn-down

  @doc """
  Recorded spend against every declared budget, for the window in force at
  `now`.

  Keys without a budget are absent rather than shown at zero: "no budget" and
  "budget untouched" are different facts, and a burn-down list that renders
  the first as the second invites someone to conclude a key is safe when
  nothing is watching it.

  Each row names the key's person (`owner`: principal id and display name),
  resolved through the roster exactly as the By person table resolves a
  request, or `nil` when the key resolves to nobody. Rows are ordered by the
  fraction of budget used, highest first.
  """
  @spec burndown(now :: DateTime.t(), mapping :: Ixway.Org.Mapping.t() | nil) :: [burndown_row()]
  def burndown(now \\ DateTime.utc_now(), mapping \\ nil) do
    mapping = mapping || Ixway.Org.global_mapping()

    keys = Repo.all(from k in Key, where: k.status == "active" and not is_nil(k.budget_usd))
    estimated = estimated_by_key(keys, now)

    keys
    |> Enum.map(fn key ->
      window = Budget.window_key(key.budget_window, now)
      spent = key |> Budget.recorded_micro(window, now) |> from_micro()

      %{
        key_id: key.id,
        name: key.name,
        owner: key_owner(key, mapping),
        window: key.budget_window,
        window_start: Budget.window_start(key.budget_window, now),
        budget_usd: key.budget_usd,
        spent_usd: spent,
        remaining_usd: Decimal.sub(key.budget_usd, spent),
        estimated_usd: Map.get(estimated, key.id),
        fraction: fraction(spent, key.budget_usd)
      }
    end)
    |> Enum.sort_by(& &1.fraction, :desc)
  end

  # The part of each window's spend that is an estimate the pricing policy
  # supplied (ADR-0300), so the panel never shows it as billed. One read per
  # window kind in use, none without a budgeted key.
  defp estimated_by_key([], _now), do: %{}

  defp estimated_by_key(keys, now) do
    keys
    |> Enum.group_by(& &1.budget_window)
    |> Enum.reduce(%{}, fn {window, group}, acc ->
      ids = Enum.map(group, & &1.id)
      since = Budget.window_start(window, now)
      until = Budget.window_end(window, now)

      from(r in "gateway_requests",
        where: r.virtual_key_id in type(^ids, {:array, :binary_id}),
        where: r.requested_at >= ^since and r.requested_at < ^until,
        where: r.cost_basis == ^UndeclaredPrice.estimated_basis() and not r.unpriced,
        group_by: r.virtual_key_id,
        select: {type(r.virtual_key_id, Ecto.UUID), sum(r.cost_usd)}
      )
      |> Repo.all()
      |> Map.new()
      |> Map.merge(acc)
    end)
  end

  # The same resolution the By person table applies to a request that carried
  # only this key: the roster's claim on the key, in the key's own project.
  defp key_owner(key, mapping) do
    identity = identity_value(key.project_id, key.id, nil, nil, nil)

    with {:principal, id} <- Ixway.Org.resolve(identity, mapping),
         %{display_name: name} <- mapping.principals[id] do
      %{id: id, name: name}
    else
      _ -> nil
    end
  end

  # Presentation only — a progress bar's width and this list's order. Every
  # figure that is *reported* stays Decimal.
  defp fraction(spent, budget) do
    if Decimal.compare(budget, 0) == :gt do
      spent |> Decimal.div(budget) |> Decimal.to_float()
    else
      0.0
    end
  end

  defp from_micro(micro), do: micro |> Decimal.new() |> Decimal.div(1_000_000)

  ## Audit invariant

  @doc """
  Findings where a dimension's slices stop summing to the raw ledger rows they
  slice.

  This is the spend report's conservation claim, checked the way ADR-0015 says
  invariants have to be checked — against recorded traffic, not only against a
  fixture. A divergence means one of three things, all defects: a bucket lost
  to an isolated side-effect failure, a request whose dimension changed after
  settlement, or a slice query that drops rows. `mix ixway.rollups.rebuild`
  repairs the first; the other two are bugs.
  """
  @spec conservation_findings(since :: DateTime.t() | nil) :: [String.t()]
  def conservation_findings(since \\ nil) do
    from = since || earliest_request()

    case from do
      nil ->
        []

      %DateTime{} = from ->
        expected = raw_totals(from)

        Enum.flat_map(dimensions(), fn dimension ->
          slices = by_dimension(dimension, from)
          compare(dimension, slices, expected)
        end)
    end
  end

  defp compare(dimension, slices, expected) do
    requests = slices |> Enum.map(& &1.requests) |> Enum.sum()
    refused = slices |> Enum.map(& &1.refused) |> Enum.sum()
    cost = slices |> Enum.map(& &1.cost_usd) |> Enum.reject(&is_nil/1) |> sum_decimals()

    request_finding =
      if requests == expected.requests do
        []
      else
        [
          "spend by #{dimension} sums to #{requests} request(s), " <>
            "but the ledger holds #{expected.requests}"
        ]
      end

    # Buckets written before refusals were counted read zero until a rebuild.
    refused_finding =
      if refused == expected.refused do
        []
      else
        [
          "spend by #{dimension} counts #{refused} policy refusal(s), " <>
            "but the ledger holds #{expected.refused} (buckets written before refusals " <>
            "were counted read zero until the rollups are rebuilt)"
        ]
      end

    cost_finding =
      if decimals_equal?(cost, expected.cost_usd) do
        []
      else
        [
          "spend by #{dimension} sums to #{money(cost)}, " <>
            "but the ledger sums to #{money(expected.cost_usd)}"
        ]
      end

    request_finding ++
      refused_finding ++
      cost_finding ++
      parts_finding(dimension, slices, expected) ++
      Rollups.input_finding(
        "spend by #{dimension}",
        InputTokens.sum(slices),
        InputTokens.sum([expected])
      )
  end

  # Buckets written before the cost parts were counted read zero until a
  # rebuild, so their estimates read as declared spend.
  defp parts_finding(dimension, slices, expected) do
    rolled = CostParts.sum(slices)
    raw = CostParts.sum([expected])

    if rolled.estimated_rows == raw.estimated_rows and
         rolled.policy_zero_rows == raw.policy_zero_rows and
         Decimal.eq?(rolled.estimated_cost_usd, raw.estimated_cost_usd) do
      []
    else
      [
        "spend by #{dimension} counts #{rolled.estimated_rows} estimated request(s) and " <>
          "#{rolled.policy_zero_rows} at $0.00 by policy, but the ledger holds " <>
          "#{raw.estimated_rows} and #{raw.policy_zero_rows} (buckets written before these " <>
          "parts were counted read zero until the rollups are rebuilt)"
      ]
    end
  end

  defp raw_totals(from) do
    Repo.one(
      from(r in RequestRecord,
        as: :request,
        where: r.requested_at >= ^from,
        select: %{
          requests: count(r.id),
          cost_usd: sum(r.cost_usd),
          token_rows: filter(count(r.id), fragment("? \\? 'input_tokens'", r.usage))
        }
      )
      |> select_merge(^%{refused: Rollups.refused_count()})
      |> select_merge(^CostParts.edge_select())
      |> select_merge(^InputTokens.edge_select())
    )
  end

  defp earliest_request do
    Repo.one(from r in RequestRecord, select: min(r.requested_at))
  end

  ## Rebuild — drift repair, shared by `mix ixway.rollups.rebuild`

  @doc """
  Re-derives every dimension's buckets from raw ledger rows. Not for the
  request path.

  Also how buckets written before the `refused` counter, the cost parts or
  the Input columns existed get them counted.
  """
  # Sobelow's SQL.Query check flags any Repo.query!; these statements are
  # built from the compile-time `@dimensions` list and `Rollups.refused_sql/0`
  # with no interpolation of anything a caller supplies (the refusal
  # dimensions are a bound parameter) — the migration's backfill SQL plus
  # the `refused` counter added after it.
  # sobelow_skip ["SQL.Query"]
  @spec rebuild() :: :ok
  def rebuild do
    Repo.transaction(fn ->
      Repo.delete_all(from(s in @table))

      for {_atom, name, _column, sql} <- @dimensions do
        Repo.query!(backfill_sql(name, sql), [Refusal.dimensions()])
      end
    end)

    :ok
  end

  defp backfill_sql(name, expression) do
    """
    INSERT INTO spend_rollups (
      bucket_start, dimension, dimension_value,
      requests, errors, refused, unpriced, baseline_unpriced, interrupted,
      saving_rows, baseline_rows, token_rows,
      cost_usd, saving_usd, baseline_cost_usd,
      input_tokens, output_tokens, cache_read_tokens,
      last_inserted_at, #{Enum.join(CostParts.columns(), ", ")},
      #{Enum.join(InputTokens.columns(), ", ")}
    )
    SELECT
      date_trunc('hour', requested_at),
      '#{name}',
      #{expression},
      count(id),
      count(id) FILTER (WHERE status <> 'ok'),
      #{Rollups.refused_sql()},
      count(id) FILTER (WHERE unpriced),
      count(id) FILTER (WHERE baseline_unpriced),
      count(id) FILTER (WHERE interrupted),
      count(id) FILTER (WHERE saving_usd IS NOT NULL),
      count(id) FILTER (WHERE baseline_cost_usd IS NOT NULL),
      count(id) FILTER (WHERE usage ? 'input_tokens'),
      COALESCE(sum(cost_usd), 0),
      COALESCE(sum(saving_usd), 0),
      COALESCE(sum(baseline_cost_usd), 0),
      COALESCE(sum((usage->>'input_tokens')::bigint), 0),
      COALESCE(sum((usage->>'output_tokens')::bigint), 0),
      COALESCE(sum((usage->>'cache_read_tokens')::bigint), 0),
      max(inserted_at),
      #{CostParts.rollup_columns_sql()},
      #{InputTokens.rollup_columns_sql()}
    FROM gateway_requests
    GROUP BY 1, 2, 3
    """
  end

  ## Plumbing

  defp fetch_dimension!(dimension) do
    case List.keyfind(@dimensions, dimension, 0) do
      nil -> raise ArgumentError, "unknown spend dimension: #{inspect(dimension)}"
      entry -> entry
    end
  end

  defp edge_end(from) do
    from
    |> DateTime.truncate(:second)
    |> beginning_of_hour()
    |> DateTime.add(3600, :second)
  end

  defp usage_tokens?(%{usage: %{} = usage}), do: Map.has_key?(usage, "input_tokens")
  defp usage_tokens?(_row), do: false

  defp decimal_sum(rows, fun) do
    rows |> Enum.map(fun) |> Enum.reject(&is_nil/1) |> sum_decimals() || Decimal.new(0)
  end

  defp token_sum(rows, key) do
    rows
    |> Enum.map(fn row -> (row.usage || %{})[key] end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sum()
  end

  defp sum_decimals([]), do: nil
  defp sum_decimals(values), do: Enum.reduce(values, Decimal.new(0), &Decimal.add/2)

  defp sum_int(groups, field), do: groups |> Enum.map(&int(Map.fetch!(&1, field))) |> Enum.sum()

  defp int(nil), do: 0
  defp int(value) when is_integer(value), do: value
  defp int(%Decimal{} = value), do: Decimal.to_integer(value)

  defp gated_decimal(contributing, _groups, _field) when contributing <= 0, do: nil

  defp gated_decimal(_contributing, groups, field) do
    groups |> Enum.map(&Map.fetch!(&1, field)) |> Enum.reject(&is_nil/1) |> sum_decimals()
  end

  # Token sums come back from the raw queries as Decimals (Postgres sums bigint
  # into numeric), and `Ixway.Observe.Rollups` reports them that way, so these
  # match rather than introducing a second convention.
  defp gated_tokens(contributing, _groups, _field) when contributing <= 0, do: nil

  defp gated_tokens(_contributing, groups, field) do
    groups |> Enum.map(&int(Map.fetch!(&1, field))) |> Enum.sum() |> Decimal.new()
  end

  defp decimals_equal?(nil, nil), do: true
  defp decimals_equal?(%Decimal{} = a, %Decimal{} = b), do: Decimal.compare(a, b) == :eq
  defp decimals_equal?(_a, _b), do: false

  defp money(nil), do: "nothing priced"
  defp money(%Decimal{} = value), do: "$" <> Decimal.to_string(value, :normal)

  defp blank_to_nil(""), do: nil
  # An identity with every component blank: no key, no account, no user, no application.
  defp blank_to_nil(@blank_identity), do: nil
  defp blank_to_nil(value), do: value

  # Sort key only, never accounting — float precision is fine for ordering,
  # and an unpriced slice sorts below every priced one rather than as zero.
  defp cost_sort(nil), do: -1.0
  defp cost_sort(%Decimal{} = value), do: Decimal.to_float(value)
end
