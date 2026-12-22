defmodule Ixway.Repo.Migrations.PublishOutputWorkContext do
  use Ecto.Migration

  def up do
    execute("""
    CREATE OR REPLACE VIEW ixq_outputs AS
    SELECT o.id, o.session_id, o.agent_id, o.turn_id, o.tool_call_id,
           o.kind, o.locator_kind, o.locator, o.repository, o.workspace,
           o.branch, o.title, o.provenance, o.confidence,
           CASE WHEN o.resolution IS NULL THEN 'unresolved' ELSE 'resolved' END AS resolution_state,
           COALESCE(o.observed_at, o.inserted_at) AS observed_at,
           k.name AS key_name, s.account_uuid, o.project_id, p.slug AS project_slug,
           ixway_work_context_names(ti.work_context) AS work_project,
           ixway_work_context_values(ti.work_context, 'repository') AS work_repository,
           ixway_work_context_values(ti.work_context, 'workspace') AS work_workspace
    FROM outputs o
    LEFT JOIN sessions s ON s.id = o.session_id
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    LEFT JOIN projects p ON p.id = o.project_id
    LEFT JOIN labeled_turns lt ON lt.turn_id = o.turn_id
    LEFT JOIN turn_insights ti ON ti.id = lt.turn_insight_id
    """)
  end

  # Additive reporting columns preserve evidence on rollback.
  def down, do: :ok
end
