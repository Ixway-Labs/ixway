defmodule Ixway.Repo.Migrations.AddAttributionToToolCalls do
  use Ecto.Migration

  # ADR-0289 decision 6: which skill, workflow or agent type a call ran
  # under, derived after accretion (`Ixway.Observe.InvocationAttribution`).
  # Nullable and default-free, so adding them rewrites no rows; NULL means
  # the call ran under no recognized activation, or was accreted before this
  # change.
  #
  # The view gains the fields at the end.
  def up do
    alter table(:tool_calls) do
      add :attributed_kind, :text
      add :attributed_name, :text
      add :attributed_source, :text
      add :attributed_confidence, :text
    end

    execute(tool_calls_view(true))
  end

  def down do
    execute("DROP VIEW ixq_tool_calls")
    execute(tool_calls_view(false))

    alter table(:tool_calls) do
      remove :attributed_kind
      remove :attributed_name
      remove :attributed_source
      remove :attributed_confidence
    end
  end

  defp tool_calls_view(attributed?) do
    """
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
           p.slug AS project_slug,
           tc.invoked_kind,
           tc.invoked_name#{if attributed?, do: ",\n       tc.attributed_kind,\n       tc.attributed_name,\n       tc.attributed_source,\n       tc.attributed_confidence"}
    FROM tool_calls tc
    JOIN sessions s ON s.id = tc.session_id
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    CROSS JOIN LATERAL (SELECT ixq_session_project(s.id) AS project_id) sc
    LEFT JOIN projects p ON p.id = sc.project_id
    LEFT JOIN content_blocks rb ON rb.hash = tc.result_block_hash
    LEFT JOIN labeled_calls lc ON lc.tool_call_id = tc.id
    LEFT JOIN call_insights ci ON ci.id = lc.call_insight_id
    """
  end
end
