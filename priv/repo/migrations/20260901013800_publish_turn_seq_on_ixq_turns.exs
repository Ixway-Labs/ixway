defmodule Ixway.Repo.Migrations.PublishTurnSeqOnIxqTurns do
  @moduledoc """
  `ixq_turns` gains the turn's position in its agent's thread (ADR-0068).

  `requested_at` binds to the request that *opened* the turn, and two turns of
  one session can share that instant — `Ixway.QueryCase`'s fixture does it
  deliberately, so two rows a fixed interval apart cannot straddle a UTC day
  boundary and split a day bucket. With `requested_at` as the only sort key
  Postgres was free to return those turns in either order, and
  `Ixway.Ask.Tools`' turn path — which promises oldest first — returned them in
  either order too. It passed on three CI shards and failed on the fourth.

  `seq` is the ordering the path actually means. `Insights.turns/2` already
  selects it; it was simply never published to the query surface.

  Appended to the end of the select list because `CREATE OR REPLACE VIEW`
  cannot rename, retype or reorder the columns a view already has — only add.
  """

  use Ecto.Migration

  def up do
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
               COALESCE(r.project_id, sk.project_id) AS project_id,
               COALESCE(rp.slug, sp.slug) AS project_slug,
               (SELECT sum(ta.tokens) FROM token_attributions ta
                 WHERE ta.gateway_request_id = m.first_request_id AND ta.superseded_by IS NULL) AS attributed_tokens,
               r.cost_usd AS request_cost_usd,
               m.seq AS seq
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
  end

  def down do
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
  end
end
