defmodule Ixway.Repo.Migrations.CreateSpendRollups do
  @moduledoc """
  Spend dimensions: hour × dimension × value, upserted additively by
  the ledger writer per commit batch (`Ixway.Observe.Spend`).

  ## Why a tall table rather than more columns on `ledger_rollups`

  `ledger_rollups` is hour × model × backend. Adding key and user to that
  compound target multiplies its cardinality by keys × users, so an
  organization with fifty keys and five hundred users would pay 25,000 buckets
  per hour per model. Keyed by `{dimension, value}` instead, the same data
  costs hour × (keys + users + models + backends) — additive, not
  multiplicative, and every dimension is one indexed range scan.

  ## Absent is a bucket, not a filter

  `dimension_value` stores '' for a request that carried no key, no user, no
  resolved model or no backend, exactly as `ledger_rollups` does for absent
  model/backend — a `NULL` would not behave in the unique upsert target. That
  is also what makes the slices *conserve*: a request with no `account_uuid`
  still lands in the user dimension, under "unattributed", so spend by user
  sums to the same ledger total as spend by model. A GROUP BY that quietly
  dropped those rows is how a spend report ends up smaller than the invoice.

  Nullable-sum semantics are preserved the same way as in `ledger_rollups`,
  through row counters (`saving_rows`, `baseline_rows`, `token_rows`, and
  `requests - unpriced`): a window with no contributing row reports nil, never
  a silent $0.

  The backfill makes existing deployments whole at migrate time;
  `mix ixway.rollups.rebuild` repeats it for drift repair.
  """

  use Ecto.Migration

  @dimensions [
    {"key", "COALESCE(virtual_key_id::text, '')"},
    {"user", "COALESCE(account_uuid, '')"},
    {"model", "COALESCE(resolved_model, '')"},
    {"backend", "COALESCE(backend_id, '')"}
  ]

  def up do
    create table(:spend_rollups, primary_key: false) do
      add :bucket_start, :utc_datetime, null: false
      add :dimension, :text, null: false
      add :dimension_value, :text, null: false, default: ""
      add :requests, :bigint, null: false, default: 0
      add :errors, :bigint, null: false, default: 0
      add :unpriced, :bigint, null: false, default: 0
      add :baseline_unpriced, :bigint, null: false, default: 0
      add :interrupted, :bigint, null: false, default: 0
      add :saving_rows, :bigint, null: false, default: 0
      add :baseline_rows, :bigint, null: false, default: 0
      add :token_rows, :bigint, null: false, default: 0
      add :cost_usd, :numeric, null: false, default: 0
      add :saving_usd, :numeric, null: false, default: 0
      add :baseline_cost_usd, :numeric, null: false, default: 0
      add :input_tokens, :bigint, null: false, default: 0
      add :output_tokens, :bigint, null: false, default: 0
      add :cache_read_tokens, :bigint, null: false, default: 0
      add :last_inserted_at, :utc_datetime_usec
    end

    create unique_index(:spend_rollups, [:bucket_start, :dimension, :dimension_value],
             name: :spend_rollups_bucket_index
           )

    # Every read is "one dimension, one window", so the range scan wants the
    # dimension first.
    create index(:spend_rollups, [:dimension, :bucket_start])

    for {dimension, expression} <- @dimensions do
      execute(backfill_sql(dimension, expression))
    end
  end

  def down do
    drop table(:spend_rollups)
  end

  defp backfill_sql(dimension, expression) do
    """
    INSERT INTO spend_rollups (
      bucket_start, dimension, dimension_value,
      requests, errors, unpriced, baseline_unpriced, interrupted,
      saving_rows, baseline_rows, token_rows,
      cost_usd, saving_usd, baseline_cost_usd,
      input_tokens, output_tokens, cache_read_tokens,
      last_inserted_at
    )
    SELECT
      date_trunc('hour', requested_at),
      '#{dimension}',
      #{expression},
      count(id),
      count(id) FILTER (WHERE status <> 'ok'),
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
      max(inserted_at)
    FROM gateway_requests
    GROUP BY 1, 2, 3
    """
  end
end
