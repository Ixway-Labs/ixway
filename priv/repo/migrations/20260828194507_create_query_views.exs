defmodule Ixway.Repo.Migrations.CreateQueryViews do
  @moduledoc """
  The `ixq_*` views the query surface reads (ADR-0068), and the table saved
  queries live in.

  Each view is `SELECT` only, over exactly the columns
  `Ixway.Query.Model` publishes — and nothing else. Verbatim bodies, block
  content, the tamper-evident chain, prefix-graph and correlation internals,
  raw error and routing JSON, key hashes, users and settings are absent by
  construction: the column list *is* the allowlist, and
  `Ixway.Query.ModelTest` introspects every view against the model so a
  later migration that adds a content column to one fails.

  The two derived scalars over JSON (`error_type`, `routing_via`) are the
  only reads of `error` and `routing_decision`; a user never sees the
  bodies those may echo.
  """

  use Ecto.Migration

  def up do
    execute("""
    CREATE VIEW ixq_requests AS
    SELECT r.id,
           r.requested_at,
           k.name AS key_name,
           r.project_id,
           p.slug AS project_slug,
           r.account_uuid,
           r.device_id,
           r.derived_session_id,
           r.derived_agent_id,
           r.session_id,
           r.request_class,
           r.resolved_model,
           r.requested_model,
           r.backend_id,
           r.ingress_dialect,
           r.egress_path,
           r.stream,
           r.status,
           r.http_status,
           (r.error ->> 'type') AS error_type,
           r.interrupted,
           r.application_name,
           r.environment,
           r.release,
           r.workflow_name,
           r.workflow_version,
           r.conversation_id,
           r.cost_provenance,
           r.unpriced,
           r.baseline_model,
           r.baseline_unpriced,
           r.shape_arm,
           r.shape_outcome,
           r.prompt_cache_arm,
           r.prompt_cache_outcome,
           r.cache_miss_class,
           r.prefix_break,
           r.policy_source,
           (r.routing_decision ->> 'resolved_via') AS routing_via,
           r.cost_usd,
           r.saving_usd,
           r.baseline_cost_usd,
           (r.usage ->> 'input_tokens')::bigint AS input_tokens,
           (r.usage ->> 'output_tokens')::bigint AS output_tokens,
           (r.usage ->> 'cache_read_tokens')::bigint AS cache_read_tokens,
           CASE
             WHEN r.usage ? 'cache_write_5m_tokens' OR r.usage ? 'cache_write_1h_tokens'
             THEN COALESCE((r.usage ->> 'cache_write_5m_tokens')::bigint, 0)
                  + COALESCE((r.usage ->> 'cache_write_1h_tokens')::bigint, 0)
           END AS cache_write_tokens,
           (r.usage ->> 'reasoning_tokens')::bigint AS reasoning_tokens,
           r.total_input_tokens,
           EXTRACT(EPOCH FROM (r.first_byte_at - r.requested_at)) * 1000 AS ttft_ms,
           EXTRACT(EPOCH FROM (r.completed_at - r.requested_at)) * 1000 AS duration_ms,
           r.replay_tokens,
           r.replay_cached_usd,
           r.replay_overpay_usd,
           r.unused_tool_def_tokens,
           r.unused_tool_def_usd,
           r.interrupted_output_tokens,
           r.interrupted_output_usd,
           r.shape_tokens_saved,
           r.shape_usd_saved,
           (r.status <> 'ok') AS is_error
    FROM gateway_requests r
    LEFT JOIN virtual_keys k ON k.id = r.virtual_key_id
    LEFT JOIN projects p ON p.id = r.project_id
    """)

    # A session's project is its key's; the latest label wins when a session
    # has been labeled more than once.
    execute("""
    CREATE VIEW ixq_sessions AS
    SELECT s.id,
           s.started_at,
           s.last_seen_at,
           s.closed_at,
           k.name AS key_name,
           k.project_id,
           p.slug AS project_slug,
           s.account_uuid,
           s.device_id,
           s.source,
           s.client_version,
           s.harness,
           s.request_count,
           s.tree_total_tokens,
           (s.closed_at IS NOT NULL) AS closed,
           EXTRACT(EPOCH FROM (s.last_seen_at - s.started_at)) / 60 AS duration_minutes,
           si.purpose,
           si.narrative,
           si.primary_activity,
           si.primary_domain,
           si.archetype,
           si.outcome,
           (si.id IS NOT NULL) AS labeled
    FROM sessions s
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    LEFT JOIN projects p ON p.id = k.project_id
    LEFT JOIN LATERAL (
      SELECT si.id, si.purpose, si.narrative, si.primary_activity, si.primary_domain,
             si.archetype, si.outcome
      FROM labeled_sessions ls
      JOIN session_insights si ON si.id = ls.session_insight_id
      WHERE ls.session_id = s.id
      ORDER BY ls.inserted_at DESC
      LIMIT 1
    ) si ON true
    """)

    # One row per hour per (dimension, value); every dimension is a full
    # partition of the ledger, which is why the planner pins exactly one.
    # The `identity` dimension is the org model's raw-claims composite and
    # is resolved by `Ixway.Org`, not exposed here.
    execute("""
    CREATE VIEW ixq_spend AS
    SELECT sr.bucket_start,
           sr.dimension,
           k.name AS key_name,
           k.project_id,
           p.slug AS project_slug,
           CASE WHEN sr.dimension = 'user' THEN NULLIF(sr.dimension_value, '') END AS account_uuid,
           CASE WHEN sr.dimension = 'model' THEN NULLIF(sr.dimension_value, '') END AS resolved_model,
           CASE WHEN sr.dimension = 'backend' THEN NULLIF(sr.dimension_value, '') END AS backend_id,
           sr.requests,
           sr.errors,
           sr.unpriced,
           sr.cost_usd,
           sr.saving_usd,
           sr.baseline_cost_usd,
           sr.input_tokens,
           sr.output_tokens,
           sr.cache_read_tokens
    FROM spend_rollups sr
    LEFT JOIN virtual_keys k ON sr.dimension = 'key' AND k.id::text = sr.dimension_value
    LEFT JOIN projects p ON p.id = k.project_id
    WHERE sr.dimension <> 'identity'
    """)

    execute("""
    CREATE VIEW ixq_keys AS
    SELECT k.id,
           k.name,
           k.status,
           k.role,
           k.project_id,
           p.slug AS project_slug,
           k.budget_usd,
           k.budget_window,
           k.inserted_at
    FROM virtual_keys k
    LEFT JOIN projects p ON p.id = k.project_id
    """)

    execute("""
    CREATE VIEW ixq_projects AS
    SELECT p.id, p.slug, p.name, p.status, p.content_tier, p.inserted_at
    FROM projects p
    """)

    create table(:saved_queries, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :text, null: false
      add :spec, :map, null: false
      add :shape, :text
      add :owner_id, references(:users, type: :uuid, on_delete: :nilify_all)
      add :shared, :boolean, null: false, default: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:saved_queries, [:owner_id, :name])
  end

  def down do
    drop table(:saved_queries)

    for view <- ~w(ixq_projects ixq_keys ixq_spend ixq_sessions ixq_requests) do
      execute("DROP VIEW IF EXISTS #{view}")
    end
  end
end
