defmodule Ixway.Repo.Migrations.IncludeGenericCacheWritesInQueryView do
  use Ecto.Migration

  def up, do: execute(requests_view(true))
  def down, do: execute(requests_view(false))

  defp requests_view(include_generic?) do
    write_presence =
      if include_generic?,
        do: "r.usage ? 'cache_write_tokens' OR ",
        else: ""

    write_count =
      if include_generic?,
        do: "COALESCE((r.usage ->> 'cache_write_tokens')::bigint, 0) + ",
        else: ""

    """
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
             WHEN #{write_presence}r.usage ? 'cache_write_5m_tokens' OR r.usage ? 'cache_write_1h_tokens'
             THEN #{write_count}COALESCE((r.usage ->> 'cache_write_5m_tokens')::bigint, 0)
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
    """
  end
end
