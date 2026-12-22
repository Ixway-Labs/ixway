defmodule Ixway.Repo.Migrations.CreateQueryBreadthViews do
  @moduledoc """
  Query breadth (ADR-0068): the remaining `ixq_*` views, and read-time
  identity on the two that already existed.

  Same rule as the first migration: each view is `SELECT` only, over
  exactly the columns `Ixway.Query.Model` publishes, and
  `Ixway.Query.SurfaceTest` holds the two equal. Block content, prose the
  model does not declare as `prose`, OTLP attributes and contents, raw
  JSON, hashes, idempotency keys and correlation internals are absent by
  construction.

  ## Identity, resolved in SQL

  `ixq_requests` and `ixq_sessions` gain `principal_id` and `org_unit_id`,
  `ixq_turns` carries them too. The resolution is `Ixway.Org.resolve/2`'s
  precedence spelled once as SQL (`ixq_identity/4`): the asserted user
  wins, then the `account_uuid` binding, then the key's own principal,
  then the application's, over the *currently valid* identities — a
  corrected claim re-attributes history, which is the point of resolving
  at read time. The unit is the principal's primary membership in force
  **at the row's own time** (`ixq_unit_at/2`, the effective dating
  `Ixway.Org.unit_at/3` applies), so a person who moved teams keeps their
  old spend in the old team. Both are `STABLE` SQL functions the planner
  never sees; `Ixway.Query.GateTest` holds them to the Elixir resolver
  over a seeded roster.
  """

  use Ecto.Migration

  def up do
    execute("""
    CREATE FUNCTION ixq_identity(asserted_user text, account text, key_id uuid, application text)
    RETURNS uuid
    LANGUAGE sql STABLE AS $$
      SELECT COALESCE(
        (SELECT pi.principal_id FROM principal_identities pi
          WHERE pi.kind = 'asserted_user' AND pi.value = asserted_user
            AND asserted_user IS NOT NULL AND asserted_user <> ''
            AND pi.valid_until IS NULL LIMIT 1),
        (SELECT pi.principal_id FROM principal_identities pi
          WHERE pi.kind = 'account_uuid' AND pi.value = account
            AND account IS NOT NULL AND account <> ''
            AND pi.valid_until IS NULL LIMIT 1),
        (SELECT pi.principal_id FROM principal_identities pi
          WHERE pi.kind = 'virtual_key' AND pi.value = key_id::text
            AND key_id IS NOT NULL
            AND pi.valid_until IS NULL LIMIT 1),
        (SELECT pi.principal_id FROM principal_identities pi
          WHERE pi.kind = 'application' AND pi.value = application
            AND application IS NOT NULL AND application <> ''
            AND pi.valid_until IS NULL LIMIT 1)
      )
    $$
    """)

    execute("""
    CREATE FUNCTION ixq_unit_at(principal uuid, at timestamptz)
    RETURNS uuid
    LANGUAGE sql STABLE AS $$
      SELECT m.org_unit_id FROM memberships m
      WHERE m.principal_id = principal AND m."primary"
        AND m.valid_from <= at AND (m.valid_until IS NULL OR m.valid_until > at)
      ORDER BY m.valid_from DESC
      LIMIT 1
    $$
    """)

    execute("DROP VIEW ixq_requests")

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
           idn.principal_id,
           ixq_unit_at(idn.principal_id, r.requested_at AT TIME ZONE 'UTC') AS org_unit_id,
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
    CROSS JOIN LATERAL (
      SELECT ixq_identity(r.asserted_user, r.account_uuid, r.virtual_key_id, r.application_name) AS principal_id
    ) idn
    """)

    execute("DROP VIEW ixq_sessions")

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
           (si.id IS NOT NULL) AS labeled,
           idn.principal_id,
           ixq_unit_at(idn.principal_id, s.started_at AT TIME ZONE 'UTC') AS org_unit_id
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
    CROSS JOIN LATERAL (
      SELECT ixq_identity(s.asserted_user, s.account_uuid, s.virtual_key_id, NULL) AS principal_id
    ) idn
    """)

    # A session's agents. The project is the session key's.
    execute("""
    CREATE VIEW ixq_agents AS
    SELECT a.id,
           a.session_id,
           a.kind,
           a.agent_key,
           a.spawn_method,
           a.spawn_confidence,
           a.first_seen_at,
           a.last_seen_at,
           k.project_id,
           p.slug AS project_slug
    FROM agents a
    JOIN sessions s ON s.id = a.session_id
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    LEFT JOIN projects p ON p.id = k.project_id
    """)

    # One row per turn boundary, labeled or not; the label is the turn
    # tier's, the request-grain columns are the request that opened the
    # turn (`messages.first_request_id`), and the time falls back to the
    # boundary's own when reingest has nilified that pointer.
    execute("""
    CREATE VIEW ixq_turns AS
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
           COALESCE(r.project_id, sk.project_id) AS project_id,
           COALESCE(rp.slug, sp.slug) AS project_slug,
           (SELECT sum(ta.tokens) FROM token_attributions ta
             WHERE ta.gateway_request_id = m.first_request_id AND ta.superseded_by IS NULL) AS attributed_tokens,
           r.cost_usd AS request_cost_usd
    FROM messages m
    JOIN agents a ON a.id = m.agent_id
    JOIN sessions s ON s.id = a.session_id
    LEFT JOIN virtual_keys sk ON sk.id = s.virtual_key_id
    LEFT JOIN projects sp ON sp.id = sk.project_id
    LEFT JOIN gateway_requests r ON r.id = m.first_request_id
    LEFT JOIN virtual_keys k ON k.id = r.virtual_key_id
    LEFT JOIN projects rp ON rp.id = r.project_id
    LEFT JOIN labeled_turns lt ON lt.turn_id = m.id
    LEFT JOIN turn_insights ti ON ti.id = lt.turn_insight_id
    CROSS JOIN LATERAL (
      SELECT ixq_identity(COALESCE(r.asserted_user, s.asserted_user),
                          COALESCE(r.account_uuid, s.account_uuid),
                          COALESCE(r.virtual_key_id, s.virtual_key_id),
                          r.application_name) AS principal_id
    ) idn
    WHERE m.turn_boundary
    """)

    # Metadata computed at accretion, never payload: the result block's
    # size is exposed, its bytes are not.
    execute("""
    CREATE VIEW ixq_tool_calls AS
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
           k.project_id,
           p.slug AS project_slug
    FROM tool_calls tc
    JOIN sessions s ON s.id = tc.session_id
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    LEFT JOIN projects p ON p.id = k.project_id
    LEFT JOIN content_blocks rb ON rb.hash = tc.result_block_hash
    LEFT JOIN labeled_calls lc ON lc.tool_call_id = tc.id
    LEFT JOIN call_insights ci ON ci.id = lc.call_insight_id
    """)

    # Live attributions only, with the ADR-0027 composition bucket derived
    # by the same CASE `Ixway.Observe.Composition` groups by.
    execute("""
    CREATE VIEW ixq_attributions AS
    SELECT ta.gateway_request_id AS request_id,
           r.derived_session_id AS session_id,
           ta.agent_id,
           r.requested_at,
           ta.direction,
           ta.method,
           ta.basis,
           c.block_type,
           c.section,
           c.role,
           c.tool_name,
           CASE
             WHEN r.request_class = 'utility' THEN 'utility'
             WHEN c.section = 'tools' THEN 'tool_defs'
             WHEN c.block_type IN ('tool_result','server_tool_result') THEN 'tool_results'
             WHEN c.block_type IN ('thinking','redacted_thinking') THEN 'thinking'
             WHEN c.block_type IN ('tool_use','server_tool_use','mcp_tool_use') THEN 'tool_use'
             WHEN c.section = 'system' OR c.role = 'system' THEN 'system_prompt'
             WHEN c.role = 'assistant' THEN 'assistant'
             WHEN c.block_type IN ('text','image','document') THEN 'user'
             ELSE 'other'
           END AS bucket,
           k.name AS key_name,
           r.resolved_model,
           r.backend_id,
           r.request_class,
           r.project_id,
           p.slug AS project_slug,
           ta.tokens,
           c.byte_len AS block_bytes
    FROM token_attributions ta
    JOIN gateway_requests r ON r.id = ta.gateway_request_id
    JOIN content_blocks c ON c.hash = ta.block_hash
    LEFT JOIN virtual_keys k ON k.id = r.virtual_key_id
    LEFT JOIN projects p ON p.id = r.project_id
    WHERE ta.superseded_by IS NULL
    """)

    # The label's view of what a turn produced. Its session is reached
    # through the turn's agent, or the tool call when reingest has nilified
    # the turn pointer.
    execute("""
    CREATE VIEW ixq_work_products AS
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
           k.project_id,
           p.slug AS project_slug
    FROM work_products wp
    LEFT JOIN messages m ON m.id = wp.turn_id
    LEFT JOIN agents a ON a.id = m.agent_id
    LEFT JOIN tool_calls tc ON tc.id = wp.tool_call_id
    LEFT JOIN sessions s ON s.id = COALESCE(a.session_id, tc.session_id)
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    LEFT JOIN projects p ON p.id = k.project_id
    """)

    # ADR-0067's durable outputs. `evidence` and `resolution` are JSON the
    # model reads two scalars from; the locator is exposed because it is
    # what the row *is*.
    execute("""
    CREATE VIEW ixq_outputs AS
    SELECT o.id,
           o.session_id,
           o.agent_id,
           o.turn_id,
           o.tool_call_id,
           o.kind,
           o.locator_kind,
           o.locator,
           o.repository,
           o.workspace,
           o.branch,
           o.title,
           o.provenance,
           o.confidence,
           CASE WHEN o.resolution IS NULL THEN 'unresolved' ELSE 'resolved' END AS resolution_state,
           COALESCE(o.observed_at, o.inserted_at) AS observed_at,
           k.name AS key_name,
           s.account_uuid,
           o.project_id,
           p.slug AS project_slug
    FROM outputs o
    LEFT JOIN sessions s ON s.id = o.session_id
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    LEFT JOIN projects p ON p.id = o.project_id
    """)

    # The roster. A principal's unit is its primary membership in force now.
    execute("""
    CREATE VIEW ixq_principals AS
    SELECT pr.id,
           pr.display_name AS name,
           pr.kind,
           pr.status,
           pr.external_ref,
           ixq_unit_at(pr.id, now()) AS org_unit_id,
           u.name AS unit_name,
           pr.inserted_at,
           pr.project_id,
           p.slug AS project_slug
    FROM principals pr
    LEFT JOIN org_units u ON u.id = ixq_unit_at(pr.id, now())
    LEFT JOIN projects p ON p.id = pr.project_id
    """)

    # The tree, with each unit's direct member count as of now — the figure
    # ADR-0066's floor is measured against.
    execute("""
    CREATE VIEW ixq_org_units AS
    SELECT u.id,
           u.name,
           u.kind,
           u.status,
           u.parent_id,
           u.path,
           u.roster_complete,
           u.inserted_at,
           u.project_id,
           p.slug AS project_slug,
           (SELECT count(*) FROM memberships m
             JOIN principals pr ON pr.id = m.principal_id AND pr.status = 'active'
             WHERE m.org_unit_id = u.id AND m."primary"
               AND m.valid_from <= now() AND (m.valid_until IS NULL OR m.valid_until > now()))::integer AS members
    FROM org_units u
    LEFT JOIN projects p ON p.id = u.project_id
    """)

    # Execution plane. Gateway rows are the cost authority (ADR-0049): a
    # run's cost is the sum over its correlated requests.
    execute("""
    CREATE VIEW ixq_runs AS
    SELECT t.id,
           encode(t.trace_id, 'hex') AS trace_hex,
           t.application_id,
           app.name AS application_name,
           t.environment,
           t.release,
           t.workflow_name,
           t.workflow_version,
           t.conversation_id,
           t.experiment_name,
           t.experiment_variant,
           t.cohort,
           t.status_code,
           t.sampled,
           t.started_at,
           t.ended_at,
           t.project_id,
           p.slug AS project_slug,
           t.span_count,
           EXTRACT(EPOCH FROM (t.ended_at - t.started_at)) * 1000 AS duration_ms,
           (SELECT sum(g.cost_usd) FROM app_spans sp
             JOIN gateway_requests g ON g.id = sp.gateway_request_id
             WHERE sp.project_id = t.project_id AND sp.trace_id = t.trace_id) AS cost_usd
    FROM app_traces t
    LEFT JOIN applications app ON app.id = t.application_id
    LEFT JOIN projects p ON p.id = t.project_id
    """)

    # `attributes`, `resource` and both contents tables are absent.
    execute("""
    CREATE VIEW ixq_spans AS
    SELECT sp.id,
           t.id AS run_id,
           encode(sp.trace_id, 'hex') AS trace_hex,
           encode(sp.span_id, 'hex') AS span_hex,
           sp.application_id,
           app.name AS application_name,
           sp.gateway_request_id AS request_id,
           sp.name,
           sp.kind,
           sp.operation_name,
           sp.agent_role,
           sp.provider_name,
           sp.model_name,
           sp.outcome,
           sp.reason_category,
           sp.definition_name,
           sp.definition_version,
           sp.branch_name,
           sp.retry_attempt,
           sp.status_code,
           sp.started_at,
           sp.project_id,
           p.slug AS project_slug,
           EXTRACT(EPOCH FROM (sp.ended_at - sp.started_at)) * 1000 AS duration_ms
    FROM app_spans sp
    LEFT JOIN app_traces t ON t.project_id = sp.project_id AND t.trace_id = sp.trace_id
    LEFT JOIN applications app ON app.id = sp.application_id
    LEFT JOIN projects p ON p.id = sp.project_id
    """)

    # `value_json` is free-form and excluded.
    execute("""
    CREATE VIEW ixq_outcomes AS
    SELECT oa.id,
           t.id AS run_id,
           encode(oa.trace_id, 'hex') AS trace_hex,
           oa.name,
           oa.value_type,
           oa.value_text,
           oa.value_boolean,
           oa.unit,
           oa.eligible,
           oa.source_kind,
           oa.rubric_name,
           oa.rubric_version,
           oa.observed_at,
           oa.project_id,
           p.slug AS project_slug,
           oa.value_number
    FROM outcome_annotations oa
    LEFT JOIN app_traces t ON t.project_id = oa.project_id AND t.trace_id = oa.trace_id
    LEFT JOIN projects p ON p.id = oa.project_id
    """)

    execute("""
    CREATE VIEW ixq_artifacts AS
    SELECT ar.id,
           t.id AS run_id,
           encode(ar.trace_id, 'hex') AS trace_hex,
           encode(ar.span_id, 'hex') AS span_hex,
           ar.name,
           ar.kind,
           ar.uri,
           ar.observed_at,
           ar.project_id,
           p.slug AS project_slug
    FROM app_artifacts ar
    LEFT JOIN app_traces t ON t.project_id = ar.project_id AND t.trace_id = ar.trace_id
    LEFT JOIN projects p ON p.id = ar.project_id
    """)

    # `comment` is free-form and excluded.
    execute("""
    CREATE VIEW ixq_feedback AS
    SELECT fb.id,
           t.id AS run_id,
           encode(fb.trace_id, 'hex') AS trace_hex,
           encode(fb.span_id, 'hex') AS span_hex,
           fb.name,
           fb.label,
           fb.source_kind,
           fb.rubric_version,
           fb.observed_at,
           fb.project_id,
           p.slug AS project_slug,
           fb.score
    FROM app_feedback fb
    LEFT JOIN app_traces t ON t.project_id = fb.project_id AND t.trace_id = fb.trace_id
    LEFT JOIN projects p ON p.id = fb.project_id
    """)

    execute("""
    CREATE VIEW ixq_prices AS
    SELECT pr.id,
           pr.pattern,
           pr.usage_type,
           pr.backend_id,
           pr.provenance,
           pr.effective_from,
           pr.effective_to,
           (pr.effective_to IS NULL) AS current,
           pr.usd_per_million
    FROM price_rows pr
    """)
  end

  def down do
    for view <-
          ~w(ixq_prices ixq_feedback ixq_artifacts ixq_outcomes ixq_spans ixq_runs ixq_org_units
             ixq_principals ixq_outputs ixq_work_products ixq_attributions ixq_tool_calls ixq_turns
             ixq_agents ixq_sessions ixq_requests) do
      execute("DROP VIEW IF EXISTS #{view}")
    end

    execute("DROP FUNCTION IF EXISTS ixq_unit_at(uuid, timestamptz)")
    execute("DROP FUNCTION IF EXISTS ixq_identity(text, text, uuid, text)")

    # The original shapes of the two views this migration widened.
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
  end
end
