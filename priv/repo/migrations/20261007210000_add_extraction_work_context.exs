defmodule Ixway.Repo.Migrations.AddExtractionWorkContext do
  use Ecto.Migration

  def up do
    for table <- [:turn_insights, :session_insights] do
      alter table(table) do
        add :work_context, :map, null: false, default: %{"contexts" => []}
      end
    end

    execute("""
    CREATE FUNCTION ixway_work_context_values(context jsonb, field text)
    RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
      SELECT string_agg(value, ', ' ORDER BY value)
      FROM (SELECT DISTINCT item->>field AS value
            FROM jsonb_array_elements(COALESCE(context->'contexts', '[]'::jsonb)) item
            WHERE item->>field IS NOT NULL) context_values
    $$
    """)

    execute("""
    CREATE FUNCTION ixway_work_context_names(context jsonb)
    RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
      SELECT ixway_work_context_values(context, 'name')
    $$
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
               m.seq AS seq,
               ixway_work_context_names(ti.work_context) AS work_project,
               ixway_work_context_values(ti.work_context, 'repository') AS work_repository,
               ixway_work_context_values(ti.work_context, 'workspace') AS work_workspace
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
           ixq_unit_at(idn.principal_id, s.started_at AT TIME ZONE 'UTC') AS org_unit_id,
           ixway_work_context_names(si.work_context) AS work_project,
           ixway_work_context_values(si.work_context, 'repository') AS work_repository,
           ixway_work_context_values(si.work_context, 'workspace') AS work_workspace
    FROM sessions s
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    CROSS JOIN LATERAL (SELECT ixq_session_project(s.id) AS project_id) sc
    LEFT JOIN projects p ON p.id = sc.project_id
    LEFT JOIN LATERAL (
      SELECT si.id, si.purpose, si.narrative, si.primary_activity, si.primary_domain,
             si.archetype, si.outcome, si.work_context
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
           p.slug AS project_slug,
           COALESCE(cr.requested_at, tr.requested_at) AS work_at,
           ixway_work_context_names(ti.work_context) AS work_project,
           ixway_work_context_values(ti.work_context, 'repository') AS work_repository,
           ixway_work_context_values(ti.work_context, 'workspace') AS work_workspace
    FROM work_products wp
    LEFT JOIN turn_insights ti ON ti.id = wp.turn_insight_id
    LEFT JOIN messages m ON m.id = wp.turn_id
    LEFT JOIN gateway_requests tr ON tr.id = m.first_request_id
    LEFT JOIN agents a ON a.id = m.agent_id
    LEFT JOIN tool_calls tc ON tc.id = wp.tool_call_id
    LEFT JOIN messages cm ON cm.id = tc.use_message_id
    LEFT JOIN gateway_requests cr ON cr.id = cm.first_request_id
    LEFT JOIN sessions s ON s.id = COALESCE(a.session_id, tc.session_id)
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    CROSS JOIN LATERAL (SELECT ixq_session_project(s.id) AS project_id) sc
    LEFT JOIN projects p ON p.id = sc.project_id
    """)
  end

  # The additive columns and views preserve historical extraction evidence.
  # Older readers ignore them; removing them needs an explicit migration.
  def down, do: :ok
end
