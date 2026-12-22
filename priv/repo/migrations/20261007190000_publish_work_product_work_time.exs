defmodule Ixway.Repo.Migrations.PublishWorkProductWorkTime do
  use Ecto.Migration

  def up do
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
           COALESCE(cr.requested_at, tr.requested_at) AS work_at
    FROM work_products wp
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

  # Removing a view column requires dropping dependent views; keep the
  # additive timestamp on rollback. Earlier readers ignore it.
  def down, do: :ok
end
