defmodule Ixway.Repo.Migrations.PublishRequestOutcomeAndRefusedInQueryViews do
  @moduledoc """
  Publishes policy refusals on the query surface.

  `ixq_requests` gains `outcome` — `ok`, `failed`, `refused` or
  `cancelled` — because a refusal (a key held to its rate limit or budget)
  is stored with status `gateway_error`, the token a real gateway fault
  stores, and only the recorded `error.dimension` tells the two apart. The
  raw `error` column stays off the surface; only the derived word is
  published. `ixq_spend` gains the rollups' `refused` count beside
  `errors`.

  Both views are widened with `CREATE OR REPLACE`, which may only append
  columns, so the new ones go last and nothing that reads the views moves.
  `down` drops and re-creates each at its previous shape, since a
  replacement cannot remove a column.

  The refusal dimensions are spelled out below rather than read from
  `Ixway.Gateway.Refusal.dimensions/0`: a view is fixed when its migration
  runs, and reading the live list here would give a fresh database and an
  upgraded one different views. `Ixway.Query.RequestOutcomeAgreementTest`
  fails when that list moves without a migration re-creating this view.
  """

  use Ecto.Migration

  @refusal_dimensions ~w(rpm tpm budget)

  def up do
    execute("CREATE OR REPLACE VIEW ixq_requests AS " <> requests_select(true))
    execute("CREATE OR REPLACE VIEW ixq_spend AS " <> spend_select(true))
  end

  def down do
    execute("DROP VIEW ixq_requests")
    execute("CREATE VIEW ixq_requests AS " <> requests_select(false))
    execute("DROP VIEW ixq_spend")
    execute("CREATE VIEW ixq_spend AS " <> spend_select(false))
  end

  defp outcome_column do
    dimensions = Enum.map_join(@refusal_dimensions, ", ", &"'#{&1}'")

    """
    ,
           CASE
             WHEN r.status = 'ok' THEN 'ok'
             WHEN r.status = 'client_cancelled' THEN 'cancelled'
             WHEN r.status = 'gateway_error' AND (r.error ->> 'dimension') IN (#{dimensions})
               THEN 'refused'
             WHEN r.status IN ('upstream_error', 'gateway_error') THEN 'failed'
           END AS outcome\
    """
  end

  # `20260922220000_include_generic_cache_writes_in_query_view`'s shape,
  # plus `outcome` at the end.
  defp requests_select(outcome?) do
    """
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
           (r.status <> 'ok') AS is_error#{if outcome?, do: outcome_column(), else: ""}
    FROM gateway_requests r
    LEFT JOIN virtual_keys k ON k.id = r.virtual_key_id
    LEFT JOIN projects p ON p.id = r.project_id
    CROSS JOIN LATERAL (
      SELECT ixq_identity(r.asserted_user, r.account_uuid, r.virtual_key_id, r.application_name) AS principal_id
    ) idn
    """
  end

  # `20260828194507_create_query_views`' shape, plus `refused` at the end.
  defp spend_select(refused?) do
    """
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
           sr.cache_read_tokens#{if refused?, do: ",\n       sr.refused", else: ""}
    FROM spend_rollups sr
    LEFT JOIN virtual_keys k ON sr.dimension = 'key' AND k.id::text = sr.dimension_value
    LEFT JOIN projects p ON p.id = k.project_id
    WHERE sr.dimension <> 'identity'
    """
  end
end
