defmodule Ixway.Repo.Migrations.AddInvocationsToToolCalls do
  use Ecto.Migration

  # ADR-0289: the skill, workflow or agent type a block says was activated.
  # `content_blocks` keeps it beside the block's identity, so a deployment
  # that stores no content can still pair it; `tool_calls` carries the call's
  # own. Nullable and default-free, so adding them rewrites no rows. Earlier
  # rows stay NULL until their history is next sent or a reingest.
  #
  # The views gain the fields at the end. An agent's type is the invocation
  # of the call that spawned it, read through the existing spawn edge rather
  # than copied onto `agents`.
  def up do
    alter table(:content_blocks) do
      add :invoked_kind, :text
      add :invoked_name, :text
    end

    alter table(:tool_calls) do
      add :invoked_kind, :text
      add :invoked_name, :text
    end

    execute(tool_calls_view(true))
    execute(agents_view(true))
  end

  def down do
    execute("DROP VIEW ixq_tool_calls")
    execute(tool_calls_view(false))
    execute("DROP VIEW ixq_agents")
    execute(agents_view(false))

    alter table(:tool_calls) do
      remove :invoked_kind
      remove :invoked_name
    end

    alter table(:content_blocks) do
      remove :invoked_kind
      remove :invoked_name
    end
  end

  defp tool_calls_view(invoked?) do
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
           p.slug AS project_slug#{if invoked?, do: ",\n       tc.invoked_kind,\n       tc.invoked_name"}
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

  defp agents_view(false) do
    """
    CREATE OR REPLACE VIEW ixq_agents AS
    SELECT a.id,
           a.session_id,
           a.kind,
           a.agent_key,
           a.spawn_method,
           a.spawn_confidence,
           a.first_seen_at,
           a.last_seen_at,
           sc.project_id,
           p.slug AS project_slug
    FROM agents a
    JOIN sessions s ON s.id = a.session_id
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    CROSS JOIN LATERAL (SELECT ixq_session_project(s.id) AS project_id) sc
    LEFT JOIN projects p ON p.id = sc.project_id
    """
  end

  defp agents_view(true) do
    """
    CREATE OR REPLACE VIEW ixq_agents AS
    SELECT a.id,
           a.session_id,
           a.kind,
           a.agent_key,
           a.spawn_method,
           a.spawn_confidence,
           a.first_seen_at,
           a.last_seen_at,
           sc.project_id,
           p.slug AS project_slug,
           st.agent_type
    FROM agents a
    JOIN sessions s ON s.id = a.session_id
    LEFT JOIN virtual_keys k ON k.id = s.virtual_key_id
    CROSS JOIN LATERAL (SELECT ixq_session_project(s.id) AS project_id) sc
    LEFT JOIN projects p ON p.id = sc.project_id
    LEFT JOIN LATERAL (
      SELECT stc.invoked_name AS agent_type
      FROM tool_calls stc
      WHERE stc.session_id = a.session_id
        AND stc.tool_use_id = a.spawning_tool_use_id
        AND stc.invoked_kind = 'agent_type'
      ORDER BY stc.inserted_at, stc.id
      LIMIT 1
    ) st ON true
    """
  end
end
