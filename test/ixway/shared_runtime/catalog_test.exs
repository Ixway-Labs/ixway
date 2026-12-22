defmodule Ixway.SharedRuntime.CatalogTest do
  use Ixway.DataCase, async: true

  # Inventory of the current migrated core. These are ownership decisions for
  # conversion, not evidence that the legacy relations already enforce RLS.
  # Oban payloads and Tayori audience/content state require tenant ownership.
  # Browser inactivity fences belong to the organization whose policy they enforce.
  # Intelligence check receipts describe a tenant's configured source and
  # feature. The VM and attempt IDs fence results across boots and retries.
  @tenant_owned ~w(
    account_access_audits account_access_grants account_auth_attempts account_export_pages account_invitations
    account_passkeys account_unit_grants agents app_artifacts app_feedback app_span_contents
    app_span_event_contents app_span_events app_span_links app_spans app_traces
    applications ask_questions automation_identities billing_documents billing_events
    block_sequences browser_session_idle_fences budget_spend_rollups call_insights capability_current
    capability_model_aliases capability_sources capture_chunks chain_anchors
    classifier_forecasts cluster_assignments codex_account_events
    codex_account_events_id_seq codex_accounts configuration_changes content_blocks
    dashboards derive_claims efficiency_assessments efficiency_comparisons efficiency_findings
    efficiency_issue_reviews efficiency_issues efficiency_occurrences efficiency_reviews
    efficiency_runs efficiency_scans efficiency_schedules efficiency_types
    escalation_judgments execution_ingest_conflicts external_identities fingerprinted_turns
    flame_nodes gateway_request_correlations gateway_requests inference_batch_items
    inference_batch_turns inference_batches intelligence_connection_checks ixq_agents ixq_artifacts ixq_attributions
    ixq_feedback ixq_keys ixq_org_units ixq_outcomes ixq_outputs ixq_prices ixq_principals
    ixq_projects ixq_requests ixq_runs ixq_sessions ixq_spans ixq_spend ixq_tool_calls
    ixq_turns ixq_work_products labeled_calls labeled_request_calls labeled_requests
    labeled_sessions labeled_turns latency_model_evaluations ledger_rollups
    local_inference_deployments local_inference_grants local_inference_resources
    local_inference_runs local_inference_steps logical_tool_calls
    managed_authority_manifests managed_authority_principals managed_authority_snapshots
    managed_owner_grants managed_ownership_state management_receipts mcp_credential_entries
    mcp_plans mcp_tokens memberships message_blocks messages model_capability_scores
    nested_tool_calls oban_jobs oban_jobs_id_seq observed_models oidc_identity_policy
    oidc_login_attempts operator_operations operator_secret_changes operator_secrets
    operator_setting_changes operator_setting_revisions operator_settings org_units
    outcome_annotations output_attributions outputs platform_usage_rollups price_rows
    principal_identities principals project_routing_profiles projects prompt_clusters
    raw_captures request_blocks request_input_blocks request_mcp_servers request_messages
    routing_control_state
    routing_feedback routing_plans routing_tariff_imports saved_queries saved_query_pins
    saved_views session_insights sessions spend_rollups subscription_quotas
    system_one_campaign_events system_one_campaigns system_one_datasets
    system_one_judgments system_one_labels system_one_outcomes tayori_campaign_steps
    tayori_campaigns tayori_categories tayori_changes tayori_deliveries tayori_dismissals
    tayori_enrollments tayori_entries tayori_events tayori_letters tayori_reactions
    tayori_reads tayori_segments tayori_settings tayori_subscribers tayori_suppressions
    tayori_translations tayori_views telemetry_credentials token_attributions
    token_measurements tool_call_outcomes tool_calls turn_fingerprints turn_insights
    usage_policy_state usage_receipts users users_tokens virtual_keys webhook_deliveries
    webhook_endpoints work_products
  )
  @standalone_only ~w(cloud_agent_connections cloud_agent_runs)
  @infrastructure ~w(
    installation_identity oban_peers phoenix_mountable_backfills phoenix_mountable_schema
    schema_migrations
  )

  # The application catalog has no reviewed public immutable relation. Tables
  # seeded from public sources can carry overrides or observations.
  test "every top-level relation in the migrated schema has an ownership classification" do
    inventory =
      Repo.query!("""
      SELECT n.nspname::text, c.relname::text
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname !~ '^pg_'
        AND n.nspname <> 'information_schema'
        AND c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f')
        AND NOT c.relispartition
      """).rows

    assert Enum.sort(inventory) ==
             Enum.sort(
               for name <- @tenant_owned ++ @standalone_only ++ @infrastructure,
                   do: ["public", name]
             )
  end

  test "physical capture partitions inherit their ownership from the catalogued parent" do
    parents =
      Repo.query!("""
      SELECT DISTINCT n.nspname::text, parent.relname::text
      FROM pg_catalog.pg_class child
      JOIN pg_catalog.pg_inherits i ON i.inhrelid = child.oid
      JOIN pg_catalog.pg_class parent ON parent.oid = i.inhparent
      JOIN pg_catalog.pg_namespace n ON n.oid = parent.relnamespace
      WHERE child.relispartition AND child.relkind IN ('r', 'p', 'f')
      """).rows

    assert parents == [["public", "raw_captures"]]
  end
end
