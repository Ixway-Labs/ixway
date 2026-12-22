defmodule Ixway.Repo.Migrations.RecordProviderServedIdentity do
  use Ecto.Migration

  # ADR-0295: what the provider's own response bytes say served a request,
  # beside what the client requested and what Ixway dispatched. Text rather
  # than varchar(255): settlement bounds every value to 255 bytes itself
  # (`Ixway.Observe.BoundedString`), and a column ceiling would turn one
  # oversize provider field into a refused 200-row ledger batch. Nullable
  # with no default, so a row settled before this migration reads NULL
  # ("not recorded"), never a guessed answer. No index (ADR-0268): the bill
  # of materials reads these within an already-bounded window.
  @columns [
    served_model:
      "The model the provider's own response bytes named, verbatim. Never defaulted from resolved_model.",
    served_source:
      "Where served_model came from: response, absent, translated, semantic_cache, no_response, unreadable, capture. NULL: row predates ADR-0295.",
    served_config_fingerprint:
      "OpenAI's system_fingerprint (provider backend configuration), verbatim. Not Ixway's own system_fingerprint section hash.",
    served_service_tier:
      "The service tier the provider reported serving under, verbatim. Recorded only; never an input to pricing.",
    served_response_id:
      "The provider's own response or message id from provider-authored bytes (Anthropic/OpenAI id, Gemini responseId).",
    provider_conversation_id:
      "The conversation the provider's own response says it belonged to (OpenAI Responses conversation.id), verbatim. Never read from the request. Outside the ledger hash chain, like upstream_request_id."
  ]

  def up do
    alter table(:gateway_requests) do
      for {column, _comment} <- @columns, do: add(column, :text)
    end

    for {column, comment} <- @columns do
      quoted = String.replace(comment, "'", "''")
      execute("COMMENT ON COLUMN gateway_requests.#{column} IS '#{quoted}'")
    end

    # Appended to the latest ixq_requests definition
    # (20261007211000_publish_request_work_context): CREATE OR REPLACE VIEW
    # may only add columns at the end.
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
           END AS outcome,
           ixway_work_context_names(ti.work_context) AS work_project,
           ixway_work_context_values(ti.work_context, 'repository') AS work_repository,
           ixway_work_context_values(ti.work_context, 'workspace') AS work_workspace,
           r.served_model,
           r.served_source,
           r.served_config_fingerprint,
           r.served_service_tier,
           r.served_response_id,
           r.provider_conversation_id
    FROM gateway_requests r
    LEFT JOIN labeled_turns lt ON lt.turn_id = r.serving_turn_id
    LEFT JOIN turn_insights ti ON ti.id = lt.turn_insight_id
    LEFT JOIN virtual_keys k ON k.id = r.virtual_key_id
    LEFT JOIN projects p ON p.id = r.project_id
    CROSS JOIN LATERAL (
      SELECT ixq_identity(r.asserted_user, r.account_uuid, r.virtual_key_id, r.application_name, r.project_id) AS principal_id
    ) idn
    """)
  end

  # Additive reporting columns; rollback retains historical evidence.
  def down, do: :ok
end
