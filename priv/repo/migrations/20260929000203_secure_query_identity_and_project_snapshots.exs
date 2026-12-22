defmodule Ixway.Repo.Migrations.SecureQueryIdentityAndProjectSnapshots do
  @moduledoc """
  Keep query authorization on stored occurrence projects, including legacy
  keys transferred before project custody became immutable. Reporting claims
  are resolved within the occurrence project and its authenticated source.

  A session and its derived records are exposed to project callers only when
  every retained occurrence agrees on one known project. The following
  migration makes session proof durable across pruning and reingest. A key/hour rollup
  additionally needs all its counted occurrences. Mixed projects, unknown
  projects and pruned evidence remain visible only to trusted system readers.
  This is intentionally conservative: current key custody cannot establish
  ownership of historical session content or spend.
  """
  use Ecto.Migration

  def up do
    execute("""
    CREATE FUNCTION ixq_identity(asserted_user text, account text, key_id uuid,
                                 application text, occurrence_project uuid)
    RETURNS uuid LANGUAGE sql STABLE AS $$
      WITH scope AS (
        SELECT COALESCE(occurrence_project,
          (SELECT k.project_id FROM virtual_keys k WHERE k.id = key_id),
          '00000000-0000-0000-0000-000000000001'::uuid) AS project_id
      )
      SELECT COALESCE(
        (SELECT pi.principal_id FROM principal_identities pi, scope sc
          WHERE pi.project_id = sc.project_id AND pi.kind = 'asserted_user'
            AND pi.value = asserted_user AND asserted_user IS NOT NULL AND asserted_user <> ''
            AND (pi.source_key_id IS NULL OR pi.source_key_id = key_id)
            AND pi.valid_until IS NULL
          ORDER BY (pi.source_key_id IS NOT NULL) DESC LIMIT 1),
        (SELECT pi.principal_id FROM principal_identities pi, scope sc
          WHERE pi.project_id = sc.project_id AND pi.kind = 'account_uuid'
            AND pi.value = account AND account IS NOT NULL AND account <> ''
            AND (pi.source_key_id IS NULL OR pi.source_key_id = key_id)
            AND pi.valid_until IS NULL
          ORDER BY (pi.source_key_id IS NOT NULL) DESC LIMIT 1),
        (SELECT pi.principal_id FROM principal_identities pi, scope sc
          WHERE pi.project_id = sc.project_id AND pi.kind = 'virtual_key'
            AND pi.value = key_id::text AND key_id IS NOT NULL
            AND pi.source_key_id IS NULL AND pi.valid_until IS NULL LIMIT 1),
        (SELECT pi.principal_id FROM principal_identities pi, scope sc
          WHERE pi.project_id = sc.project_id AND pi.kind = 'application'
            AND pi.value = application AND application IS NOT NULL AND application <> ''
            AND (pi.source_key_id IS NULL OR pi.source_key_id = key_id)
            AND pi.valid_until IS NULL
          ORDER BY (pi.source_key_id IS NOT NULL) DESC LIMIT 1)
      )
    $$
    """)

    execute("""
    CREATE OR REPLACE FUNCTION ixq_identity(asserted_user text, account text,
                                            key_id uuid, application text)
    RETURNS uuid LANGUAGE sql STABLE AS $$
      SELECT ixq_identity(asserted_user, account, key_id, application, NULL::uuid)
    $$
    """)

    execute("""
    CREATE FUNCTION ixq_session_project(session uuid)
    RETURNS uuid LANGUAGE sql STABLE AS $$
      SELECT CASE WHEN count(DISTINCT r.project_id) = 1
                         AND count(r.project_id) = count(*)
        THEN min(r.project_id::text)::uuid END
      FROM gateway_requests r WHERE r.derived_session_id = session
    $$
    """)

    execute("""
    CREATE FUNCTION ixq_rollup_project(key_id uuid, bucket timestamp, expected bigint)
    RETURNS uuid LANGUAGE sql STABLE AS $$
      SELECT CASE WHEN count(*) = expected AND count(DISTINCT r.project_id) = 1
                         AND count(r.project_id) = count(*)
        THEN min(r.project_id::text)::uuid END
      FROM gateway_requests r
      WHERE r.virtual_key_id = key_id AND r.requested_at >= bucket
        AND r.requested_at < bucket + interval '1 hour'
    $$
    """)

    execute("""
    CREATE OR REPLACE VIEW ixq_requests AS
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
           idn.principal_id,
           ixq_unit_at(idn.principal_id, r.requested_at AT TIME ZONE 'UTC') AS org_unit_id,
           r.cost_usd,
           r.saving_usd,
           r.baseline_cost_usd,
           (r.usage ->> 'input_tokens')::bigint AS input_tokens,
           (r.usage ->> 'output_tokens')::bigint AS output_tokens,
           (r.usage ->> 'cache_read_tokens')::bigint AS cache_read_tokens,
           CASE
             WHEN r.usage ? 'cache_write_tokens' OR r.usage ? 'cache_write_5m_tokens' OR r.usage ? 'cache_write_1h_tokens'
             THEN COALESCE((r.usage ->> 'cache_write_tokens')::bigint, 0) + COALESCE((r.usage ->> 'cache_write_5m_tokens')::bigint, 0)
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
           (r.status <> 'ok') AS is_error,
           CASE
             WHEN r.status = 'ok' THEN 'ok'
             WHEN r.status = 'client_cancelled' THEN 'cancelled'
             WHEN r.status = 'gateway_error' AND (r.error ->> 'dimension') IN ('rpm', 'tpm', 'budget')
               THEN 'refused'
             WHEN r.status IN ('upstream_error', 'gateway_error') THEN 'failed'
           END AS outcome
    FROM gateway_requests r
    LEFT JOIN virtual_keys k ON k.id = r.virtual_key_id
    LEFT JOIN projects p ON p.id = r.project_id
    CROSS JOIN LATERAL (
      SELECT ixq_identity(r.asserted_user, r.account_uuid, r.virtual_key_id, r.application_name, r.project_id) AS principal_id
    ) idn
    """)

    execute("""
    CREATE OR REPLACE VIEW ixq_spend AS
    SELECT sr.bucket_start,
           sr.dimension,
           k.name AS key_name,
           sc.project_id,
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
           sr.cache_read_tokens,
           sr.refused
    FROM spend_rollups sr
    LEFT JOIN virtual_keys k ON sr.dimension = 'key' AND k.id::text = sr.dimension_value
    CROSS JOIN LATERAL (
      SELECT CASE WHEN sr.dimension = 'key'
        THEN ixq_rollup_project(k.id, sr.bucket_start, sr.requests) END AS project_id
    ) sc
    LEFT JOIN projects p ON p.id = sc.project_id
    WHERE sr.dimension <> 'identity'
    """)

    execute("""
    CREATE OR REPLACE VIEW ixq_sessions AS
    SELECT s.id,
           s.started_at,
           s.last_seen_at,
           s.closed_at,
           k.name AS key_name,
           sc.project_id,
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
           (si.id IS NOT NULL) AS labeled,
           idn.principal_id,
           ixq_unit_at(idn.principal_id, s.started_at AT TIME ZONE 'UTC') AS org_unit_id
    FROM sessions s
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    CROSS JOIN LATERAL (SELECT ixq_session_project(s.id) AS project_id) sc
    LEFT JOIN projects p ON p.id = sc.project_id
    LEFT JOIN LATERAL (
      SELECT si.id, si.purpose, si.narrative, si.primary_activity, si.primary_domain,
             si.archetype, si.outcome
      FROM labeled_sessions ls
      JOIN session_insights si ON si.id = ls.session_insight_id
      WHERE ls.session_id = s.id
      ORDER BY ls.inserted_at DESC
      LIMIT 1
    ) si ON true
    CROSS JOIN LATERAL (
      SELECT CASE WHEN sc.project_id IS NOT NULL THEN
        ixq_identity(s.asserted_user, s.account_uuid, s.virtual_key_id, NULL, sc.project_id) END AS principal_id
    ) idn
    """)

    execute("""
    CREATE OR REPLACE VIEW ixq_agents AS
    SELECT a.id,
           a.session_id,
           a.kind,
           a.agent_key,
           a.spawn_method,
           a.spawn_confidence,
           a.first_seen_at,
           a.last_seen_at,
           sc.project_id,
           p.slug AS project_slug
    FROM agents a
    JOIN sessions s ON s.id = a.session_id
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    CROSS JOIN LATERAL (SELECT ixq_session_project(s.id) AS project_id) sc
    LEFT JOIN projects p ON p.id = sc.project_id
    """)

    execute("""
    CREATE OR REPLACE VIEW ixq_tool_calls AS
    SELECT tc.id,
           tc.session_id,
           tc.agent_id,
           tc.tool_name,
           tc.is_error,
           (tc.spawned_agent_id IS NOT NULL) AS spawned,
           tc.spawned_agent_id,
           ci.summary,
           (ci.id IS NOT NULL) AS labeled,
           tc.inserted_at,
           rb.byte_len AS result_bytes,
           sc.project_id,
           p.slug AS project_slug
    FROM tool_calls tc
    JOIN sessions s ON s.id = tc.session_id
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    CROSS JOIN LATERAL (SELECT ixq_session_project(s.id) AS project_id) sc
    LEFT JOIN projects p ON p.id = sc.project_id
    LEFT JOIN content_blocks rb ON rb.hash = tc.result_block_hash
    LEFT JOIN labeled_calls lc ON lc.tool_call_id = tc.id
    LEFT JOIN call_insights ci ON ci.id = lc.call_insight_id
    """)

    execute("""
    CREATE OR REPLACE VIEW ixq_work_products AS
    SELECT wp.id,
           wp.kind,
           wp.source,
           wp.title,
           wp.detail,
           wp.turn_id,
           wp.tool_call_id,
           wp.output_id,
           COALESCE(a.session_id, tc.session_id) AS session_id,
           wp.inserted_at,
           sc.project_id,
           p.slug AS project_slug
    FROM work_products wp
    LEFT JOIN messages m ON m.id = wp.turn_id
    LEFT JOIN agents a ON a.id = m.agent_id
    LEFT JOIN tool_calls tc ON tc.id = wp.tool_call_id
    LEFT JOIN sessions s ON s.id = COALESCE(a.session_id, tc.session_id)
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    CROSS JOIN LATERAL (SELECT ixq_session_project(s.id) AS project_id) sc
    LEFT JOIN projects p ON p.id = sc.project_id
    """)

    execute("""
    CREATE OR REPLACE VIEW ixq_turns AS
        SELECT m.id AS turn_id,
               a.session_id,
               m.agent_id,
               m.first_request_id AS request_id,
               COALESCE(r.requested_at, m.inserted_at) AS requested_at,
               ti.activity,
               ti.domain,
               ti.summary,
               NULLIF(array_to_string(ti.keywords, ', '), '') AS keywords,
               ti.model_id AS label_model,
               ti.backend_id AS label_backend,
               (ti.id IS NOT NULL) AS labeled,
               k.name AS key_name,
               r.resolved_model,
               r.backend_id,
               r.account_uuid,
               idn.principal_id,
               ixq_unit_at(idn.principal_id, COALESCE(r.requested_at, m.inserted_at) AT TIME ZONE 'UTC') AS org_unit_id,
               sc.project_id,
               sp.slug AS project_slug,
               (SELECT sum(ta.tokens) FROM token_attributions ta
                 WHERE ta.gateway_request_id = m.first_request_id AND ta.superseded_by IS NULL) AS attributed_tokens,
               r.cost_usd AS request_cost_usd,
               m.seq AS seq
        FROM messages m
        JOIN agents a ON a.id = m.agent_id
        JOIN sessions s ON s.id = a.session_id
        LEFT JOIN virtual_keys sk ON sk.id = s.virtual_key_id
        CROSS JOIN LATERAL (SELECT ixq_session_project(s.id) AS project_id) sc
        LEFT JOIN projects sp ON sp.id = sc.project_id
        LEFT JOIN gateway_requests r ON r.id = m.first_request_id
        LEFT JOIN virtual_keys k ON k.id = r.virtual_key_id
        LEFT JOIN projects rp ON rp.id = r.project_id
        LEFT JOIN labeled_turns lt ON lt.turn_id = m.id
        LEFT JOIN turn_insights ti ON ti.id = lt.turn_insight_id
        CROSS JOIN LATERAL (
          SELECT CASE WHEN sc.project_id IS NOT NULL THEN
            ixq_identity(COALESCE(r.asserted_user, s.asserted_user),
                              COALESCE(r.account_uuid, s.account_uuid),
                              COALESCE(r.virtual_key_id, s.virtual_key_id),
                              r.application_name, sc.project_id) END AS principal_id
        ) idn
        WHERE m.turn_boundary
    """)
  end

  def down do
    raise Ecto.MigrationError,
          "Historical project authorization cannot be safely downgraded; restore a pre-migration backup"
  end
end
