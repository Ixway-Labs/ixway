defmodule Ixway.Repo.Migrations.AddNestedToolCalls do
  use Ecto.Migration

  # ADR-0285: the calls a Codex code-mode `exec` program makes become derived
  # rows beside the wire call, and `logical_tool_calls` is the one place an
  # analysis reads both layers. Every added column is nullable and
  # default-free, so no existing row is rewritten.
  def change do
    # Settlement keeps the program's calls and the output's evidence beside
    # the block identity, as ADR-0278 does for the call id, so capture-off
    # deployments derive the same rows.
    alter table(:content_blocks) do
      add :tool_program_complete, :boolean
      add :tool_nested_names, {:array, :text}
      add :tool_nested_input_sha256s, {:array, :binary}
      add :tool_script_status, :text
      add :tool_step_errors, {:array, :boolean}
    end

    # Each half lands independently; the attribution needs both.
    alter table(:tool_calls) do
      add :program_complete, :boolean
      add :script_status, :text
      add :step_errors, {:array, :boolean}
    end

    create table(:nested_tool_calls, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :tool_call_id, references(:tool_calls, type: :binary_id, on_delete: :delete_all),
        null: false

      add :session_id, :binary_id, null: false
      add :agent_id, :binary_id, null: false
      add :ordinal, :integer, null: false
      add :tool_name, :text, null: false
      add :input_sha256, :binary
      add :is_error, :boolean

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:nested_tool_calls, [:tool_call_id, :ordinal])
    create index(:nested_tool_calls, [:agent_id, :tool_name, :input_sha256])
    create index(:nested_tool_calls, [:session_id, :tool_name])

    execute(
      """
      CREATE VIEW logical_tool_calls AS
      SELECT t.id, t.session_id, t.agent_id, t.tool_use_id, NULL::uuid AS parent_id,
             NULL::integer AS ordinal, t.tool_name, t.input_sha256, t.is_error,
             t.result_sha256, t.use_message_id, t.use_block_hash, t.result_message_id,
             t.result_block_hash,
             EXISTS (SELECT 1 FROM nested_tool_calls n WHERE n.tool_call_id = t.id) AS has_nested
      FROM tool_calls t
      UNION ALL
      SELECT n.id, n.session_id, n.agent_id, t.tool_use_id, t.id, n.ordinal, n.tool_name,
             n.input_sha256, n.is_error, t.result_sha256, t.use_message_id, t.use_block_hash,
             t.result_message_id, t.result_block_hash, false
      FROM nested_tool_calls n
      JOIN tool_calls t ON t.id = n.tool_call_id
      """,
      "DROP VIEW logical_tool_calls"
    )
  end
end
