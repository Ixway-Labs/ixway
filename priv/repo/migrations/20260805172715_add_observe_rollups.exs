defmodule Ixway.Repo.Migrations.AddObserveRollups do
  @moduledoc """
  Incremental rollups so the heaviest recurring reads stop scanning raw ledger
  rows.

  `ledger_rollups` is hour × model × backend, upserted additively by the
  ledger writer per commit batch; `Ixway.Observe.Rollups` reads whole buckets
  and raw-scans only the partial edge hour, so a 30-day overview aggregate
  touches ~720 rows instead of every request ever settled. Absent model or
  backend is stored as '' (not NULL) so the unique upsert target behaves on
  every supported Postgres; readers translate back to nil.

  The nullable-sum semantics of the raw queries are preserved via row
  counters: `priced` is derivable as `requests - unpriced`, and
  `saving_rows`/`token_rows` record how many rows contributed a non-NULL
  saving or usage, so a window with none reports nil — never a silent $0.

  `budget_spend_rollups` is one row per {key, serialized window}: the 30s
  budget re-warm becomes a point read instead of a per-key window SUM over
  raw rows. It is not backfilled here — `Ixway.Gateway.Budget.warm/0` falls
  back to the raw SUM for a missing row and writes what it finds.

  The backfill below makes existing deployments' dashboards whole at migrate
  time; `mix ixway.rollups.rebuild` repeats it for drift repair.
  """

  use Ecto.Migration

  def up do
    create table(:ledger_rollups, primary_key: false) do
      add :bucket_start, :utc_datetime, null: false
      add :resolved_model, :text, null: false, default: ""
      add :backend_id, :text, null: false, default: ""
      add :requests, :bigint, null: false, default: 0
      add :errors, :bigint, null: false, default: 0
      add :unpriced, :bigint, null: false, default: 0
      add :baseline_unpriced, :bigint, null: false, default: 0
      add :interrupted, :bigint, null: false, default: 0
      add :saving_rows, :bigint, null: false, default: 0
      add :token_rows, :bigint, null: false, default: 0
      add :cost_usd, :numeric, null: false, default: 0
      add :saving_usd, :numeric, null: false, default: 0
      add :input_tokens, :bigint, null: false, default: 0
      add :output_tokens, :bigint, null: false, default: 0
      add :cache_read_tokens, :bigint, null: false, default: 0
      add :last_inserted_at, :utc_datetime_usec
    end

    create unique_index(:ledger_rollups, [:bucket_start, :resolved_model, :backend_id],
             name: :ledger_rollups_bucket_index
           )

    create table(:budget_spend_rollups, primary_key: false) do
      add :virtual_key_id, :binary_id, null: false
      add :window_key, :text, null: false
      add :micro_usd, :bigint, null: false, default: 0
    end

    create unique_index(:budget_spend_rollups, [:virtual_key_id, :window_key],
             name: :budget_spend_rollups_key_window_index
           )

    # Make existing deployments whole: fold every settled row into its bucket.
    # One statement, one pass; large ledgers pay it once, at migrate time.
    execute """
    INSERT INTO ledger_rollups (
      bucket_start, resolved_model, backend_id,
      requests, errors, unpriced, baseline_unpriced, interrupted,
      saving_rows, token_rows,
      cost_usd, saving_usd, input_tokens, output_tokens, cache_read_tokens,
      last_inserted_at
    )
    SELECT
      date_trunc('hour', requested_at),
      COALESCE(resolved_model, ''),
      COALESCE(backend_id, ''),
      count(id),
      count(id) FILTER (WHERE status <> 'ok'),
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
      max(inserted_at)
    FROM gateway_requests
    GROUP BY 1, 2, 3
    """
  end

  def down do
    drop table(:budget_spend_rollups)
    drop table(:ledger_rollups)
  end
end
